# Istio ambient roll-out completion — Phase 3A (first new-namespace group) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Enroll the first high-level Phase 3 group — `papra`, `sleep-analyzer`, `nats`, `rustfs`, and the rest of `projectcontour` — into the ambient mesh with dedicated identities, principal-only AuthorizationPolicies, preserved `papra`/`docling` egress isolation, retired ingress NetworkPolicies, and a recorded Phase 3A audit.

**Architecture:** For each namespace, land a policy/SA prep PR, then a namespace-label capture PR, then a post-capture cleanup PR (except `projectcontour`, whose prep is the `contour` AP, capture is the namespace label, and cleanup removes existing pod ambient labels). Pre-stage APs, temporary outer `15008` NP rules, temporary link-local probe rules, and explicit egress rules while unmeshed; roll identity changes with health gates; capture through `istio.io/dataplane-mode: ambient`; force fresh connections and verify timestamped allowed evidence; then retire ingress NPs. Keep persistent SAs/assignments through rollback; rollback restores original NPs, verifies continued HBONE, removes the namespace label, verifies uncaptured plaintext, and only then removes transitional rules.

**Tech Stack:** Istio 1.32.2 ambient (ztunnel, AuthorizationPolicy, istio-cni), Kubernetes 1.37.3+, Calico 3.33.1 IPIP, ArgoCD Applications, Helm (`papra` 1.0.5, `nats` 2.15.4, `rustfs` 1.1.0, `opentelemetry-collector` 0.185.0), OpenTofu 1.13.13, VolSync, kube-prometheus-stack 96.9.5, kustomize/vendir, yq, jq, kubeconform, pluto, promtool, the runbook probe-Job helper.

**Spec:** `docs/superpowers/specs/2026-12-25-istio-ambient-rollout-completion-phase-3a-new-namespaces-design.md`

> **Status: complete (2026-12-26).** All 16 tasks landed and verified (one PR per task, each merged with ArgoCD Synced/Healthy and live verification before the next); the execution record is appended at the end of this file. This plan implemented only Phase 3A; later Phase 3 groups remain out of scope.
>
> **Rule references:** `design rule N` means the high-level design's Decision rules; `runbook pattern rule N` means the numbered rules in `docs/istio-ambient-runbook.md`.

## Global Constraints

- **Scope is Phase 3A only.** In scope: `papra`, `sleep-analyzer`, `nats`, `rustfs`, and the `contour` remainder of `projectcontour`; the exact SAs/APs/temporary NP rules and cleanup in Tasks 1–16. Out of scope: `hyperdx`, `argocd`, `woodpecker`, `default`, `media`; `monitoring`/`cnpg-system` namespace labels; `barman-cloud`; WeKnora app/docreader SA split; legacy LAN TLS/auth; waypoints/Gateway API/L7/sidecars/`PeerAuthentication`/new egress policy beyond preserving `papra`/`docling`; any new AP source `ipBlock` or PodCIDR rule; changes to `istio-alerts.yaml`, KSM allowlists, promtool tests, CNPG, or later-group manifests.
- **One PR per task.** Branch each task from current `origin/main` in an isolated worktree; open its PR; do not start the next task until the prior PR is merged, ArgoCD is Synced/Healthy, and live verification passes. Never push to `main`. Record both spec and plan paths in every PR body. The orchestrator commits, merges, and performs live-cluster mutations; implementers edit files only and must not stage, commit, push, or mutate the cluster.
- **Git hygiene.** Preserve unrelated working-tree changes; stage explicit paths only (`git add <path>...`); never use blanket `git add`; run `git diff --cached --check` before committing. Stage explicit files before validators because `.ci/validate.sh` uses `git ls-files`.
- **Policy-before-capture (design rule 9), pre-stage refinement.** Pre-stage APs and transitional NP rules while unmeshed (a Phase 1-style refinement of rule 9 step 2, same as Phase 2, to avoid cross-resource sync races); they are inert while unmeshed. Namespace-label capture PRs change only the label. Cleanup/retirement PRs run only after capture and flow verification. Never remove an ALLOW policy while its workload remains captured; mesh-wide `istio-system/allow-nothing` fails closed.
- **No AP/source IP rules.** All new APs are principal-only except the two design-rule-2 from-less LAN-open rules (NATS `4222`; RustFS `9000`/`9001`). No AP has a source `ipBlock` or `15008` in its rules. The only `ipBlock` entries in Phase 3A are the temporary link-local `169.254.7.127/32` NP probe rules in Tasks 1, 4, 7, and 10, deleted with their NPs. Never pair an inner application port with `15008` in one NP rule. `sleep-analyzer/deny-ingress` stays empty until deletion.
- **One ingress policy layer per meshed workload.** Remove ingress NetworkPolicies after capture; preserve egress-only `papra-egress` and docling egress NP. Envoy keeps `ambient.istio.io/bypass-inbound-capture: "true"` and `envoy-allow-all`; existing `python-envoy-authz-allow` and `otel-collector-allow` stay unchanged. `projectcontour` keeps Envoy at the boundary.
- **Render first; stop on chart drift.** For each chart-changing prep PR (`papra`, `nats`, `rustfs`), render the pinned chart with intended values and record actual SA names/labels/automount/update strategy before any live change. If rendered values differ from the spec, stop and update the spec before proceeding. In particular NATS chart 2.15.4 must render SAs `nats`/`nats-box`, `serviceAccountName` assignments, `automountServiceAccountToken: false`, and `statefulSet.merge.spec.updateStrategy: {type: OnDelete, rollingUpdate: null}`; RustFS 1.1.0 must render `serviceAccount.automount: false`; Papra must render `app.kubernetes.io/name: papra` pod labels and no NetworkPolicy when `networkPolicy.enabled: false`.
- **Identity changes persist.** Keep dedicated SAs and `serviceAccountName` assignments through capture and rollback; reverting an identity migration is a separate controlled rollout. Policy-only pre-stage PRs are inert and may be reverted before capture. Do not leave workloads referencing a removed SA.
- **RustFS rollout safety.** StatefulSet rolling updates are not constrained by the PDB. Change only `serviceAccount.automount` (no pod-template rollout marker); replace pods one at a time through the eviction API with the per-pod gates below. Never overlap a node drain/kured reboot/upgrade with a RustFS or NATS replacement.
- **NATS rollout safety.** Use the temporary `OnDelete` update strategy so each server pod is replaced deliberately; restore default RollingUpdate in cleanup. After every replacement verify actual stream health, not just pod readiness.
- **Forced fresh-connection evidence.** Adding a namespace label does not take over established TCP connections. After capture, force new connections as specified per task and record source principal, destination port, and timestamp after capture from ztunnel allowed logs or connection state plus application metrics. If allowed logs only appear at connection close (runbook note), use in-pod `/proc/net/tcp*` or ztunnel state plus app metrics; never rely on pre-capture sockets or health endpoints alone. Never use `time_connect` as a policy signal. Intentional denials are measured in destination ztunnel deny logs (`allow policies exist, but none allowed`), not Calico assumptions.
- **Live safety.** Verify `kubectl config current-context` is `kubernetes-admin@kubernetes` before every live step; stop if different. Wait at least the 5-minute `IstioPodNotCaptured` window after capture changes. Check `IstioPodNotCaptured`, `IstioPolicyDenials`, and existing alert families quiet/healthy on both `prom-kp` replicas; compare KSM intent/captured UID sets to live expected/captured UID sets (not alert quietness alone). Never query KSM label/annotation metrics through Thanos; use local `prom-kp`.
- **No secrets in output.** Never print, save, or paste certificate, private-key, token, Secret values, or full ztunnel `config_dump` (it contains workload certificates). Filter dumps to namespace/name/SA/protocol. Port-forwards use PID/trap cleanup. RustFS write probes read credentials via `secretKeyRef`/env without echoing them.
- **Capacity and alerts.** Check every desired ztunnel pod after namespace transitions and cleanup; stop and roll back if sustained CPU > 0.4 cores, memory > 400 MiB, or sustained CFS throttling appears (limits 500m/512Mi). Two consecutive samples over threshold are sustained; isolated decaying background throttling is observation only.
- **Negative and egress tests.** Use the runbook's isolated probe Job pattern with explicit cleanup; distinguish intentional denials from scheduling/image/exec failures. Once `projectcontour` is labeled, an unmeshed/plaintext probe must carry `istio.io/dataplane-mode: none`. After each cleanup verify the negative matrix (wrong meshed SA, unmeshed restricted port, NATS 8222/6222, RustFS metrics, contour 8001, Papra/Docling egress).
- **Short-lived workloads are mandatory evidence.** Papra mover next 30-minute run, RustFS Sync-hook Jobs and CronJob runs (both reconciler instances), and Contour certgen runs on label/cleanup syncs must each be observed captured (`redirection=enabled`) and completed before namespace close-out. Prefer natural runs; when triggering RustFS, confirm no active Job (`concurrencyPolicy: Forbid`) and clean OpenTofu baseline, never overlap manual/scheduled applies, and delete manual triggers afterwards. Reserve idle/untested only for genuinely optional traffic.
- **Rollback order.** (1) restore original pre-Phase-3A NPs alongside transitional HBONE/probe rules if removed; (2) verify live policy shapes and continued HBONE connectivity/probes; (3) revert namespace label; (4) confirm pods uncaptured and verify fresh plaintext connectivity/probes; (5) remove transitional rules only after recovery. For `papra` restore chart `networkPolicy.enabled: true` before adjusting explicit egress; for `projectcontour` before pod-label cleanup revert only unmeshes contour (8 pod-labeled pods stay captured; certgen re-runs), after pod-label cleanup restore the 8 pod labels first, verify capture, then revert label and verify plaintext xDS. Keep SAs/assignments.
- **Validation.** For every manifest change run `sh .ci/validate.sh` and `sh .ci/validate-pluto.sh`; for Helm value changes run `sh .ci/validate-helm.sh` (if the known local Immich schema/renderer abort occurs, record it, independently render touched apps via `.ci/lib/render-helm.sh`, and rely on CI `validate-helm`; never skip a real failure). For vendored/kustomize changes render with `kubectl kustomize vendored/contour` and validate output with kubeconform. No PrometheusRule changes are expected.
- **Runner context.** All live operations use a temporary shell with `set -euo pipefail` and cleanup traps; a transient rollout can leave pods `Progressing`, so do not close the task until health gates settle.

## Common verification recipes

Run from the task worktree. Never print secrets.

```bash
# Context and Applications
kubectl config current-context                 # expect kubernetes-admin@kubernetes
kubectl -n argocd get applications -o json \
  | jq -r '[.items[] | select(.status.sync.status!="Synced" or .status.health.status!="Healthy") | .metadata.name] | .[]'
# Expected: empty at task close (transient Progressing during rollout is not a close gate).
```

```bash
# Dynamic expected/live ambient UID sets (labels + pod-level ambient intent;
# Succeeded/completed Job pods are excluded because phase != Running).
kubectl get ns -l istio.io/dataplane-mode=ambient -o json | jq -r '.items[].metadata.name' | sort > /tmp/phase3a-labeled-ns.txt
LABELED_JSON=$(jq -R -s 'split("\n") | map(select(length>0))' /tmp/phase3a-labeled-ns.txt)
kubectl get pods -A -o json | jq -r --argjson labeled "$LABELED_JSON" '
  .items[] as $p |
  select($p.status.phase=="Running" and ($p.spec.hostNetwork|not)) |
  select(($p.metadata.labels["istio.io/dataplane-mode"]//"") != "none") |
  select((($labeled | index($p.metadata.namespace)) != null)
    or (($p.metadata.labels["istio.io/dataplane-mode"]//"") == "ambient")) |
  [$p.metadata.namespace,$p.metadata.name,$p.metadata.uid] | @tsv' | sort > /tmp/phase3a-expected-running.tsv
kubectl get pods -A -o json | jq -r '
  .items[] | select(.status.phase=="Running" and (.spec.hostNetwork|not)) |
  select(.metadata.annotations["ambient.istio.io/redirection"]=="enabled") |
  [.metadata.namespace,.metadata.name,.metadata.uid] | @tsv' | sort > /tmp/phase3a-live-captured.tsv
diff -u /tmp/phase3a-expected-running.tsv /tmp/phase3a-live-captured.tsv
# Expected: empty diff. Transient Running VolSync movers / rustfs reconcile pods
# are included while active; re-run after they finish before closing a gate.
```

KSM intent and captured UID checks on both `prom-kp` replicas (port-forward with trap cleanup):

```bash
INTENT_QUERY='max by (namespace, pod, uid) ((max by (namespace,pod,uid) (kube_pod_status_phase{phase="Running"} == 1) * on(namespace,pod,uid) group_left() max by (namespace,pod,uid) (kube_pod_info{host_network="false"}) * on(namespace,pod,uid) group_left() max by (namespace,pod,uid) (kube_pod_labels{label_istio_io_dataplane_mode="ambient"})) or (max by (namespace,pod,uid) (kube_pod_status_phase{phase="Running"} == 1) * on(namespace,pod,uid) group_left() max by (namespace,pod,uid) (kube_pod_info{host_network="false"}) * on(namespace) group_left() max by (namespace) (kube_namespace_labels{label_istio_io_dataplane_mode="ambient"}) unless on(namespace,pod,uid) max by (namespace,pod,uid) (kube_pod_labels{label_istio_io_dataplane_mode="none"})))'
CAPTURED_QUERY='max by (namespace, pod, uid) (kube_pod_annotations{annotation_ambient_istio_io_redirection="enabled"} == 1) and on(namespace,pod,uid) (max by (namespace,pod,uid) (kube_pod_status_phase{phase="Running"} == 1) * on(namespace,pod,uid) group_left() max by (namespace,pod,uid) (kube_pod_info{host_network="false"}))'
for i in 0 1; do
  port=$((19190 + i))
  kubectl -n monitoring port-forward "pod/prometheus-prom-kp-prometheus-${i}" "${port}:9090" >"/tmp/prom-pf-${i}.log" 2>&1 &
  PF=$!
  trap 'kill "$PF" 2>/dev/null || true; rm -f /tmp/prom-pf-*.log' EXIT
  sleep 1
  curl -fsSG "http://127.0.0.1:${port}/api/v1/query" --data-urlencode "query=$INTENT_QUERY" \
    | jq -r '.data.result[] | [.metric.namespace,.metric.pod,.metric.uid] | @tsv' | sort > "/tmp/ksm-intent-prom-kp-${i}.tsv"
  diff -u /tmp/phase3a-expected-running.tsv "/tmp/ksm-intent-prom-kp-${i}.tsv"
  curl -fsSG "http://127.0.0.1:${port}/api/v1/query" --data-urlencode "query=$CAPTURED_QUERY" \
    | jq -r '.data.result[] | [.metric.namespace,.metric.pod,.metric.uid] | @tsv' | sort > "/tmp/ksm-captured-prom-kp-${i}.tsv"
  diff -u /tmp/phase3a-live-captured.tsv "/tmp/ksm-captured-prom-kp-${i}.tsv"
  curl -fsSG "http://127.0.0.1:${port}/api/v1/query" \
    --data-urlencode 'query=ALERTS{alertname=~"IstioPodNotCaptured|IstioPolicyDenials|Nats.*|CNPG.*|WeKnora.*|PrometheusExt.*|OtelCollector.*|AgentGateway.*|AgentTraceConnector.*"}' \
    | jq -r '.data.result | length'
  kill "$PF" 2>/dev/null || true; trap - EXIT; rm -f "/tmp/prom-pf-${i}.log"
done
# Expected: empty intent/captured diffs on both replicas; alerT count 0 (transient
# short-lived jobs may need a re-sample after they finish). Query local prom-kp only.
```

```bash
# Pod inventory/selectors (substitute namespace; export no secrets)
kubectl -n <ns> get pods -o json | jq -r '.items[] |
  [.metadata.name,.metadata.uid,.status.phase,(.spec.serviceAccountName//"default"),
   (.spec.automountServiceAccountToken|tostring),
   (.metadata.labels["istio.io/dataplane-mode"]//"-"),
   (.metadata.annotations["ambient.istio.io/redirection"]//"missing"),
   (.metadata.annotations["ambient.istio.io/bypass-inbound-capture"]//"-"),
   (.metadata.annotations["cni.projectcalico.org/allowedSourcePrefixes"]//"none")] | @tsv' | sort

# AuthorizationPolicy status/shape
kubectl -n <ns> get authorizationpolicy -o json | jq -r '.items[] |
  [.metadata.name, (.status.conditions[]?|select(.type=="ZtunnelAccepted")|.status//"missing"),
   ([.spec.rules[]?.from[]?.source.ipBlocks // empty]|length)] | @tsv'
# Expected: ZtunnelAccepted=True; 0 source ipBlocks; no 15008 in AP rules.

# Verify no AP source ipBlocks/no paired inner+15008 anywhere live
kubectl get authorizationpolicy -A -o json | jq '[.items[]|.spec.rules[]?.from[]?.source.ipBlocks? // empty]|length'   # 0
kubectl get networkpolicy -A -o json | jq '[.items[]|.spec.ingress[]?|select((.ports//[])|map(.port)|index(15008) and length>1)]|length'   # 0
```

```bash
# Filtered ztunnel workload identity dump (NEVER print full config_dump)
ZT=$(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
kubectl -n istio-system port-forward "pod/$ZT" 15000:15000 >/tmp/zt-pf.log 2>&1 &
ZTPF=$!; trap 'kill "$ZTPF" 2>/dev/null || true; rm -f /tmp/zt-pf.log' EXIT
sleep 2
curl -fsS http://127.0.0.1:15000/config_dump \
  | jq -r '.workloads[] | select(.namespace|IN("papra","sleep-analyzer","nats","rustfs","projectcontour")) |
      [.namespace,.name,.serviceAccount,.protocol] | @tsv' | sort
kill "$ZTPF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/zt-pf.log
# Expected: every in-scope Running pod protocol HBONE with its SA after capture.

# Timestamped allowed/deny evidence (substitute source regex and destination port)
# For fresh connections, close the server/client connection first; access log
# lines may appear only on close. Never use time_connect as policy signal.
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=15m --tail=10000 \
  | grep -E 'src[.]identity="spiffe://cluster[.]local/ns/<src-ns>/sa/<src-sa>"' \
  | grep -E 'dst[.]hbone_addr=[^ ]*:(<port>)' | tail -20
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=15m --tail=10000 \
  | grep 'allow policies exist, but none allowed' | tail -20 || true
# For still-open connections, corroborate with /proc/net/tcp* inside the source pod
# and application metrics/logs timestamped after capture; record both in the PR.
```

```bash
# ztunnel capacity gate (every desired ztunnel pod; use both prom-kp replicas for metrics)
kubectl -n istio-system get ds ztunnel -o jsonpath='{.status.desiredNumberScheduled}{"\t"}{.status.numberReady}{"\n"}'
kubectl -n istio-system top pod -l app=ztunnel --containers
PROMQ='http://127.0.0.1:19190/api/v1/query'
kubectl -n monitoring port-forward pod/prometheus-prom-kp-prometheus-0 19190:9090 >/tmp/prom-pf.log 2>&1 &
PF=$!; trap 'kill "$PF" 2>/dev/null || true; rm -f /tmp/prom-pf.log' EXIT
sleep 1
curl -fsSG "$PROMQ" --data-urlencode 'query=max by (pod) (rate(container_cpu_usage_seconds_total{namespace="istio-system",container="istio-proxy"}[5m]))'
curl -fsSG "$PROMQ" --data-urlencode 'query=max by (pod) (container_memory_working_set_bytes{namespace="istio-system",container="istio-proxy"})'
curl -fsSG "$PROMQ" --data-urlencode 'query=max by (pod) (rate(container_cpu_cfs_throttled_periods_total{namespace="istio-system",container="istio-proxy"}[5m]) / rate(container_cpu_cfs_periods_total{namespace="istio-system",container="istio-proxy"}[5m]))'
kill "$PF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/prom-pf.log
# Fail/rollback at sustained CPU >0.4 cores, memory >400MiB, or throttling >0.05
# twice consecutively; isolated decaying throttling is an observation only.
```

## Review Focus

- **Chart values drift can change SA names/selectors/automount/update strategy before capture.** Assert rendered output for NATS/RustFS/Papra in each prep task and stop/update the spec on mismatch; wrong principals would fail only when fresh connections are opened.
- **Established connections mask a wrong policy.** Every capture task forces fresh connections (server/client reconnect/removal/restart) and records timestamped allowed evidence; health checks on existing keepalive/xDS/routes/peer sockets are not acceptance evidence.
- **NATS quorum and RustFS write availability can fail between pod replacements.** Use OnDelete/eviction one pod at a time, verify stream replicas/leaders and RustFS four-drive-online/replication/write gates after each replacement, and stop/rollback on any failure; never rely on StatefulSet rollout + PDB.
- **Unwanted traffic must remain denied after ingress NPs disappear.** Run the post-cleanup negative matrix (wrong meshed SA, unmeshed restricted port, NATS 8222/6222, RustFS metrics, contour 8001) and Papra/Docling egress probes; distinguish ztunnel denials from operational failures.
- **Short-lived workloads can silently miss capture.** Mandatory captured+completed runs for the Papra mover, both RustFS Sync-hook and CronJob instances, and Contour certgen are verified with timestamps; never close on a partial sample or overlap manual/scheduled RustFS applies.

---

### Task 1: Pre-stage `papra` identities, AuthorizationPolicies, egress-preserving NP, and transitional rules

**Files:**
- Create: `papra/istio-authorizationpolicies.yaml`
- Create: `papra/networkpolicies.yaml`
- Modify: `papra/docling.yaml`
- Modify: `papra/application.papra-app.yaml` (comment only for chart pin; render check only for NP)

**Interfaces:**
- Consumes: existing chart NP `papra` (Ingress+Egress), docling NP (Ingress+Egress), existing SA `papra`, `projectcontour` Envoy identity.
- Produces: SA `papra/docling`; APs `papra-allow`, `docling-allow`; explicit egress-only NP `papra-egress`; transitional NP `papra-ingress-transition`; temporary docling ingress rules `15008` and link-local `5001`; prepared for Task 2 label-only capture and Task 3 cleanup.

- [x] **Step 1: Create `papra/istio-authorizationpolicies.yaml` exactly as below**

```yaml
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: papra-allow
  namespace: papra
spec:
  selector:
    matchLabels:
      app.kubernetes.io/name: papra
  action: ALLOW
  rules:
    - from:
        - source:
            principals:
              - cluster.local/ns/projectcontour/sa/envoy
      to:
        - operation:
            ports: ["1221"]
---
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: docling-allow
  namespace: papra
spec:
  selector:
    matchLabels:
      app.kubernetes.io/name: docling
  action: ALLOW
  rules:
    - from:
        - source:
            principals:
              - cluster.local/ns/papra/sa/papra
      to:
        - operation:
            ports: ["5001"]
```

- [x] **Step 2: Create `papra/networkpolicies.yaml` with the pre-staged egress policy and temporary ingress policy**

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: papra-egress
  namespace: papra
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: papra
      app.kubernetes.io/instance: papra
  policyTypes:
    - Egress
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - protocol: UDP
          port: 53
        - protocol: TCP
          port: 53
    - to:
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: docling
      ports:
        - protocol: TCP
          port: 15008
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: papra-ingress-transition
  namespace: papra
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: papra
      app.kubernetes.io/instance: papra
  policyTypes:
    - Ingress
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: projectcontour
          podSelector:
            matchLabels:
              app: envoy
      ports:
        - protocol: TCP
          port: 15008
    - from:
        - ipBlock:
            cidr: 169.254.7.127/32
      ports:
        - protocol: TCP
          port: 1221
```

- [x] **Step 3: Update `papra/docling.yaml` with SA `docling`, `serviceAccountName`, and temporary ingest rules**

Add before the Deployment:
```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: docling
  namespace: papra
automountServiceAccountToken: false
```
Add to Deployment pod spec: `serviceAccountName: docling` (keep `automountServiceAccountToken: false`). Add to NetworkPolicy `docling` ingress:
```yaml
    - from:
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: papra
      ports:
        - protocol: TCP
          port: 15008
    - from:
        - ipBlock:
            cidr: 169.254.7.127/32
      ports:
        - protocol: TCP
          port: 5001
```
Keep the existing plaintext papra→5001 ingress and DNS-only egress unchanged in this task.

- [x] **Step 4: Fix the stale Papra chart comment and run render assertions**

In `papra/application.papra-app.yaml`, change the `targetRevision` comment reference from chart `1.0.4` to `1.0.5` (no `networkPolicy.enabled` change yet). Render with `.ci/lib/render-helm.sh` (or `helm template` with the chart cache) and assert:
- Deployment pod labels include `app.kubernetes.io/name: papra` and `app.kubernetes.io/instance: papra`;
- docling pod labels include `app.kubernetes.io/name: docling`, `app.kubernetes.io/instance: docling`;
- chart NetworkPolicy still renders as current combined Ingress+Egress shape; no `15008` in chart NP;
- docling Deployment renders `serviceAccountName: docling`, `automountServiceAccountToken: false`.

- [x] **Step 5: Stage and validate; commit and open PR**

```bash
git add papra/istio-authorizationpolicies.yaml papra/networkpolicies.yaml papra/docling.yaml papra/application.papra-app.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
sh .ci/validate-helm.sh
git commit -m "feat(istio): pre-stage papra identity and policies"
```
Use PR body recording the spec/plan paths and that this is policy/SA prep only (no ambient label). On merge/orchestrator live prep: wait for apps `papra` and `papra-app` Synced/Healthy; verify `ServiceAccount/docling`, docling pod uses SA `docling`, `papra-allow`/`docling-allow` accepted `ZtunnelAccepted=True`, exact NP shapes; verify link-local probes and Papra through Envoy still work while unmeshed; no pod captures yet (`projectcontour` pre-existing ambient pods unchanged).

---

### Task 2: Label `papra` namespace and capture `papra`/`docling`

**Files:**
- Modify: `papra/namespace.papra.yaml`

**Interfaces:**
- Consumes: Task 1 APs/SA/temp NPs/egress NP.
- Produces: `istio.io/dataplane-mode: ambient` on `papra` namespace; both papra pods captured; fresh-connection evidence; ready for Task 3 cleanup.

- [x] **Step 1: Add the namespace label**

```yaml
apiVersion: v1
kind: Namespace
metadata:
  labels:
    kubernetes.io/metadata.name: papra
    istio.io/dataplane-mode: ambient
  name: papra
```

- [x] **Step 2: Stage/validate/commit and PR**

```bash
git add papra/namespace.papra.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "feat(istio): label papra namespace for ambient capture"
```
PR body: label-only capture; spec/plan paths.

- [x] **Step 3: Orchestrator live capture verification**

After merge and Argo sync, force fresh connections: replace `papra` and `docling` pods one at a time (verify each new pod captured before next; document one-replica downtime in low activity), then run a fresh Papra document upload/OCR path through Envoy (use existing authenticated browser/API flow or probe helper; do not print secrets). Verify:
- papra and docling both `redirection=enabled`, no `allowedSourcePrefixes`;
- `papra-allow` and `docling-allow` `ZtunnelAccepted=True`, exact rules from Task 1; AP zero source ipBlocks/no 15008;
- timestamped ztunnel allowed evidence for `projectcontour/sa/envoy` → 1221 and `papra/sa/papra` → 5001 after fresh connections;
- `IstioPodNotCaptured`/`IstioPolicyDenials` quiet, KSM expected/captured UID diffs empty on both prom-kp replicas, both apps healthy, probes pass, ztunnel capacity gate passes;
- no ingress NP changed yet (chart NP `papra` + `docling` transitional still present, `papra-egress` present).

---

### Task 3: Complete `papra` cleanup and verify egress preservation/negative matrix

**Files:**
- Modify: `papra/application.papra-app.yaml`
- Modify: `papra/networkpolicies.yaml`
- Modify: `papra/docling.yaml`

**Interfaces:**
- Consumes: Task 2 verified capture.
- Produces: chart NP disabled/pruned; temp `papra-ingress-transition` deleted; `papra-egress` egress-only exact shape; docling NP egress-only DNS; VolSync mover evidence; final Papra state.

- [x] **Step 1: Disable chart NetworkPolicy, delete temp papra ingress NP, make docling NP egress-only**

In `papra/application.papra-app.yaml`, set `networkPolicy.enabled: false` and remove the now-unused ingress/egress value blocks (keep a comment: ingress retired; explicit egress NP `papra-egress` owned in `papra/networkpolicies.yaml`; egress isolation preserved with Docling 15008). In `papra/networkpolicies.yaml`, delete the `papra-ingress-transition` document, keep only `papra-egress`. In `papra/docling.yaml`, change NetworkPolicy to `policyTypes: [Egress]` and delete the entire `ingress:` block (keep DNS egress).

- [x] **Step 2: Render assert and validate/commit/PR**

```bash
RENDER=$(mktemp); trap 'rm -f "$RENDER"' EXIT
# Render papra chart via the repository helper or helm template; assert no NetworkPolicy in rendered output:
#   yq ea 'select(.kind=="NetworkPolicy")' "$RENDER" | wc -l  -> 0
git add papra/application.papra-app.yaml papra/networkpolicies.yaml papra/docling.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
sh .ci/validate-helm.sh
git commit -m "chore(istio): retire papra ingress network policy"
```
PR body records retention of `papra-egress` and docling egress-only DNS.

- [x] **Step 3: Orchestrator live cleanup verification**

Verify after both `papra` and `papra-app` sync:
- chart NP gone; temp papra ingress NP gone; live `papra-egress` exact shape: podSelector papra, `policyTypes: [Egress]`, egress DNS to kube-system/k8s-app=kube-dns on UDP+TCP 53 and docling podSelector TCP 15008; no residual 5001 egress; docling NP Egress-only DNS; `kubectl get np -n papra` exactly 2; both apps Synced/Healthy independently.
- fresh Papra upload/OCR through Envoy succeeds; link-local probes pass; captured set remains captured; APs accepted; KSM diffs empty.
- negative/egress matrix using the runbook probe Job helper with cleanup traps: wrong meshed SA to Papra 1221/Docling 5001 denied with ztunnel deny log; egress tests run inside the existing Papra and Docling pods (e.g. `kubectl exec` with Node/Python one-liner) to attempt a connection to an unrelated non-DNS destination and verify no connection succeeds (no new label-matched probe pod that could join a Service).
- mandatory VolSync mover: wait for next 30-minute `ReplicationSource/papra` mover, verify its pod captured (`redirection=enabled`), completes Succeeded, `lastSync` advances; record UID/time.
- capacity gate; alerts quiet; no unexpected NPs elsewhere.

---

### Task 4: Pre-stage `sleep-analyzer` SAs, AuthorizationPolicy, and transitional NP rules

**Files:**
- Modify: `sleep-analyzer/rbac.sleep-analyzer.yaml`
- Modify: `sleep-analyzer/workloads.sleep-analyzer.yaml`
- Create: `sleep-analyzer/istio-authorizationpolicies.yaml`
- Modify: `sleep-analyzer/networkpolicy.sleep-analyzer.yaml`

**Interfaces:**
- Consumes: existing `sleep-worker` SA/RoleBinding; existing two NPs.
- Produces: SAs `sleep-web`, `sleep-stager-ezscore`, `sleep-stager-ensemble`, `sleep-stager-sleepecg`; AP `sleep-web-allow`; temporary Envoy `15008` + link-local `8080` rules on `allow-contour-to-sleep-web`; ready for Task 5.

- [x] **Step 1: Add four SAs to `sleep-analyzer/rbac.sleep-analyzer.yaml`**

Append four ServiceAccount documents (`sleep-web`, `sleep-stager-ezscore`, `sleep-stager-ensemble`, `sleep-stager-sleepecg`) each with `namespace: sleep-analyzer` and `automountServiceAccountToken: false`. Keep `sleep-worker` SA/Role/RoleBinding unchanged.

- [x] **Step 2: Assign SAs and create AP**

In `sleep-analyzer/workloads.sleep-analyzer.yaml`, set `serviceAccountName` to match each Deployment (`sleep-stager-ezscore`, `sleep-stager-ensemble`, `sleep-stager-sleepecg`, `sleep-web`); keep existing `automountServiceAccountToken: false` and all other fields. Create `sleep-analyzer/istio-authorizationpolicies.yaml`:
```yaml
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: sleep-web-allow
  namespace: sleep-analyzer
spec:
  selector:
    matchLabels:
      app: sleep-web
  action: ALLOW
  rules:
    - from:
        - source:
            principals:
              - cluster.local/ns/projectcontour/sa/envoy
      to:
        - operation:
            ports: ["8080"]
```

- [x] **Step 3: Add temporary NP rules**

In `sleep-analyzer/networkpolicy.sleep-analyzer.yaml`, add to `allow-contour-to-sleep-web`:
```yaml
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: projectcontour
          podSelector:
            matchLabels:
              app: envoy
      ports:
        - protocol: TCP
          port: 15008
    - from:
        - ipBlock:
            cidr: 169.254.7.127/32
      ports:
        - protocol: TCP
          port: 8080
```
Keep existing Envoy→8080 rule and `deny-ingress` unchanged in this task.

- [x] **Step 4: Validate/commit/PR and live prep rollout**

```bash
git add sleep-analyzer/rbac.sleep-analyzer.yaml sleep-analyzer/workloads.sleep-analyzer.yaml sleep-analyzer/istio-authorizationpolicies.yaml sleep-analyzer/networkpolicy.sleep-analyzer.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "feat(istio): pre-stage sleep-analyzer identities and policies"
```
After merge, wait for app `sleep-analyzer` sync and rollouts (stagers Recreate one replica; sleep-web RollingUpdate) to complete; verify four Deployments use new SAs, automount false, `sleep-worker` still SA `sleep-worker` automount true with RoleBinding unchanged, all 5 pods Ready unmeshed (`redirection` missing), AP accepted, exact NP shape; verify probes and HTTPProxy route still healthy.

---

### Task 5: Label `sleep-analyzer` namespace and capture all five workloads

**Files:**
- Modify: `sleep-analyzer/namespace.sleep-analyzer.yaml`

**Interfaces:**
- Consumes: Task 4 prep.
- Produces: namespace ambient label; all 5 pods captured; fresh `sleep-web` connection evidence; ready for Task 6.

- [x] **Step 1: Add namespace label**

```yaml
apiVersion: v1
kind: Namespace
metadata:
  labels:
    kubernetes.io/metadata.name: sleep-analyzer
    istio.io/dataplane-mode: ambient
  name: sleep-analyzer
```

- [x] **Step 2: Validate/commit/PR**

```bash
git add sleep-analyzer/namespace.sleep-analyzer.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "feat(istio): label sleep-analyzer namespace for ambient capture"
```

- [x] **Step 3: Orchestrator live capture verification**

After merge/sync, replace `sleep-web` pod (RollingUpdate) to force fresh connection; verify fresh HTTPProxy request to `sleep-apps.somemissing.info` (or documented URL) returns expected response. Verify:
- all 5 pods captured, `redirection=enabled`, no `allowedSourcePrefixes`;
- `sleep-web-allow` accepted exact rule Envoy→8080; APs zero ipBlocks;
- timestamped ztunnel evidence for Envoy→sleep-web 8080 after fresh connection;
- worker/stager NATS and RustFS links remain connected/healthy after capture (outbound unmeshed destinations still usable; record); probes pass; `sleep-worker` can still patch its Fitbit-token Secret via `kubectl auth can-i patch secrets/sleep-fitbit-token --as=system:serviceaccount:sleep-analyzer:sleep-worker` (no secret values);
- KSM expected/captured diffs empty; alerts quiet; capacity gate; all 5 pods Ready no unexpected restarts;
- both ingress NPs still present until Task 6.

---

### Task 6: Retire `sleep-analyzer` NetworkPolicies and verify negative tests

**Files:**
- Delete: `sleep-analyzer/networkpolicy.sleep-analyzer.yaml`

**Interfaces:**
- Consumes: Task 5 verified capture.
- Produces: no NetworkPolicy in `sleep-analyzer`; negative access verified; final sleep state until later tasks.

- [x] **Step 1: Delete the NetworkPolicy file**

```bash
git rm -- sleep-analyzer/networkpolicy.sleep-analyzer.yaml
```
No egress policy exists in this namespace; all captured workloads rely on default-deny ingress plus `sleep-web-allow`.

- [x] **Step 2: Validate/commit/PR**

```bash
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "chore(istio): retire sleep-analyzer network policies"
```
(The deletion is already staged by `git rm --`; do not use blanket staging.)

- [x] **Step 3: Orchestrator live cleanup verification**

Verify `kubectl -n sleep-analyzer get networkpolicy` empty; all 5 pods still captured; AP accepted; probes and HTTPProxy fresh request still succeed; negative matrix: wrong meshed SA to sleep-web 8080 denied (ztunnel deny log), unmeshed plaintext caller denied; sleep-worker Fitbit-token role still works; NATS/RustFS client connectivity healthy; KSM diffs empty; alerts quiet; capacity gate; record in PR evidence.

---

### Task 7: Pre-stage `nats` SAs, AuthorizationPolicy, transitional NP, and run the pre-capture gated replacement round

**Files:**
- Modify: `application.nats.yaml`
- Create: `istio-authorizationpolicy-nats.yaml`
- Modify: `nats-networkpolicy.yaml`

**Interfaces:**
- Consumes: unmeshed NATS StatefulSet/nats-box; current NP; no existing `statefulSet`/SA config.
- Produces: chart SAs `nats` and `nats-box` (automount false), temporary `OnDelete` update strategy; AP `nats-allow`; transitional `15008` and link-local `8222` NP rules; prep-phase gated pod replacement round; ready for Task 8 capture.

- [x] **Step 1: Update `application.nats.yaml` values**

Add under `valuesObject:` at the same level as `config:`, `container:`, etc.:
```yaml
        serviceAccount:
          enabled: true
          merge:
            automountServiceAccountToken: false
        statefulSet:
          merge:
            spec:
              updateStrategy:
                type: OnDelete
                rollingUpdate: null
```
Under the existing `natsBox:` block (same level as `contextsSecret:`/`contexts:`) add:
```yaml
          serviceAccount:
            enabled: true
            merge:
              automountServiceAccountToken: false
```
Preserve all existing values and patch semantics.

- [x] **Step 2: Create `istio-authorizationpolicy-nats.yaml`**

```yaml
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: nats-allow
  namespace: nats
spec:
  selector:
    matchLabels:
      app.kubernetes.io/component: nats
      app.kubernetes.io/name: nats
  action: ALLOW
  rules:
    - to:
        - operation:
            ports: ["4222"]
    - from:
        - source:
            principals:
              - cluster.local/ns/nats/sa/nats
      to:
        - operation:
            ports: ["6222"]
    - from:
        - source:
            principals:
              - cluster.local/ns/monitoring/sa/prom-kp-prometheus
      to:
        - operation:
            ports: ["7777"]
```

- [x] **Step 3: Add transitional NATS NP rules**

Add to `nats-networkpolicy.yaml`:
```yaml
    - ports:
        - protocol: TCP
          port: 15008
    - from:
        - ipBlock:
            cidr: 169.254.7.127/32
      ports:
        - protocol: TCP
          port: 8222
```
Keep existing 4222 (from-less), 6222 (nats pods), 7777 (monitoring Prometheus) rules.

- [x] **Step 4: Render assert and validate/commit/PR**

```bash
git add application.nats.yaml istio-authorizationpolicy-nats.yaml nats-networkpolicy.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
sh .ci/validate-helm.sh
# Render nats 2.15.4 with app values and assert:
# - ServiceAccounts nats and nats-box exist with automountServiceAccountToken: false
# - StatefulSet pod spec serviceAccountName: nats; deployment nats-box serviceAccountName: nats-box
# - StatefulSet spec.updateStrategy.type: OnDelete
git commit -m "feat(istio): pre-stage nats identities and policies"
```

- [x] **Step 5: Orchestrator pre-capture gated replacement round (first of two rounds)**

After merge/sync, AP accepted; run first replacement round via `kubectl -n nats delete pod nats-0`, then watch new pod; verify after each:
- pod Ready, 3/3 server pods Ready, `nats --context app server list` shows 3 servers;
- every stream (`nats --context app stream ls -n` then `stream info <stream>`) shows 3 healthy/current replicas with leader; `nats --context app server report jetstream` meta leader count 1; PodMonitor targets 3/3 up; nats-box Ready with SA nats-box; probes 8222 pass; AP accepted; no capture yet (all unmeshed).
Replace `nats-1` then `nats-2` one at a time with the same gates. `nats-box` rolling is harmless. Confirm pre-capture route 6222 still plaintext/healthy; do not capture until all three new pods verified (capture happens Task 8). Record timestamps and evidence.

---

### Task 8: Label `nats` namespace and capture NATS with fresh-connection evidence

**Files:**
- Modify: `namespace.nats.yaml`

**Interfaces:**
- Consumes: Task 7 prep and pre-capture replacement round.
- Produces: namespace ambient label; all 4 nodes captured; second gated replacement round for fresh connections; NATS CLI/peer/client evidence; ready for Task 9.

- [x] **Step 1: Add namespace label**

```yaml
apiVersion: v1
kind: Namespace
metadata:
  labels:
    kubernetes.io/metadata.name: nats
    istio.io/dataplane-mode: ambient
  name: nats
```

- [x] **Step 2: Validate/commit/PR**

```bash
git add namespace.nats.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "feat(istio): label nats namespace for ambient capture"
```

- [x] **Step 3: Orchestrator live capture verification (second gated replacement round)**

After sync and capture, replace all three NATS server pods one at a time again using the same stream/leader/PodMonitor gates as Task 7 Step 5; this forces all routes/client connections to reconnect through captured NATS. After each replacement require three servers, three healthy/current stream replicas, meta leader 1, PodMonitor targets up; stop/rollback immediately on failure. Then:
- run explicit fresh `nats --context app` pub/sub from `nats-box` (idle container: exec CLI; subscribe then publish unique subject, verify received message; record command/output, no secrets);
- restart one sleep-analyzer stager pod to force a fresh app client; verify LAN `sleep-capture` reconnects (new client session/connection evidence or client metrics);
- verify `nats-0/1/2` and `nats-box` captured (`redirection=enabled`), SA names nats/nats-box, automount false, no `allowedSourcePrefixes`;
- AP `nats-allow` accepted exact 3 rules, no AP ipBlocks; timestamped ztunnel evidence for route principal `nats`→6222 and captured clients→4222 (with connection state/metrics fallback for still-open);
- probes 8222 pass, NATS/routes healthy, alerts quiet, KSM expected/captured diffs empty, capacity gate; ingress NP `nats` still present until Task 9.

---

### Task 9: Retire `nats` NetworkPolicy, restore RollingUpdate, and verify negative matrix

**Files:**
- Modify: `nats-networkpolicy.yaml` (delete file or remove NP document; prefer delete file)
- Modify: `application.nats.yaml` (replace temporary `statefulSet.merge.spec.updateStrategy` OnDelete block with the explicit original default RollingUpdate — the chart base omits `updateStrategy`, so deleting the block leaves the live StatefulSet OnDelete)

**Interfaces:**
- Consumes: Task 8 verified capture.
- Produces: no NATS NP; StatefulSet default RollingUpdate restored; negative probes verified; NATS final state.

- [x] **Step 1: Delete NP and restore default update strategy**

Delete `nats-networkpolicy.yaml` entirely (or remove the NP document; record no egress policy exists). In `application.nats.yaml`, replace the temporary `statefulSet.merge.spec.updateStrategy` OnDelete block with the explicit original default (`type: RollingUpdate`, `rollingUpdate: {maxUnavailable: 1, partition: 0}`); do not delete the block — the chart base omits `updateStrategy`, so removal leaves the live StatefulSet OnDelete. Keep `serviceAccount` and `natsBox.serviceAccount` changes.

- [x] **Step 2: Validate/commit/PR**

```bash
git rm -- nats-networkpolicy.yaml
git add application.nats.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
sh .ci/validate-helm.sh
git commit -m "chore(istio): retire nats network policy"
```
(Use explicit staged path; deletion with `git rm -- path`.)

- [x] **Step 3: Orchestrator live cleanup verification**

Verify StatefulSet `spec.updateStrategy` is the explicit RollingUpdate (`maxUnavailable: 1`, `partition: 0`, not a deletion-reverted default); all 4 pods captured; AP accepted; no NetworkPolicy in nats; NATS streams 3 replicas healthy/meta leader 1/targets up; fresh `nats-box` CLI pub/sub still succeeds; probes pass; negative matrix: unauthorized caller to NATS 8222 denied and NATS 6222 denied (ztunnel deny log; 4222 remains from-less by design), wrong meshed SA to NATS 6222 denied; KSM diffs empty; alerts quiet; capacity gate; record evidence.

---

### Task 10: Pre-stage `rustfs` SA/automount, APs, transitional NPs, and run pre-capture controlled eviction round

**Files:**
- Modify: `application.rustfs.yaml`
- Create: `istio-authorizationpolicy-rustfs.yaml`

**Interfaces:**
- Consumes: existing RustFS StatefulSet/metrics Deployment, two NPs in extraManifests, reconciler SAs.
- Produces: chart SA `rustfs` automount false; new SA/metrics `rustfs-metrics`; APs `rustfs-allow`, `rustfs-metrics-allow`; transitional NP rules; pre-capture controlled single-pod replacements; ready for Task 11.

- [x] **Step 1: Update `application.rustfs.yaml` chart values and extraManifests**

Add under `valuesObject`:
```yaml
        serviceAccount:
          automount: false
```
Add in `extraManifests` a ServiceAccount and metrics pod fields:
```yaml
          - apiVersion: v1
            kind: ServiceAccount
            metadata:
              name: rustfs-metrics
              namespace: rustfs
            automountServiceAccountToken: false
```
and add these fields under the existing `rustfs-metrics` Deployment `spec.template.spec` (do not replace the pod spec or its containers):
```yaml
                  serviceAccountName: rustfs-metrics
                  automountServiceAccountToken: false
```
Do not add a pod-template annotation/rollout marker to the RustFS StatefulSet.

Add transitional NP rules in `extraManifests`:
- to `NetworkPolicy/rustfs`, add:
```yaml
                - ports:
                    - protocol: TCP
                      port: 15008
                - from:
                    - ipBlock:
                        cidr: 169.254.7.127/32
                  ports:
                    - protocol: TCP
                      port: 9000
```
- to `NetworkPolicy/rustfs-metrics`, add:
```yaml
                - from:
                    - podSelector:
                        matchLabels:
                          app.kubernetes.io/name: rustfs
                  ports:
                    - protocol: TCP
                      port: 15008
                - from:
                    - namespaceSelector:
                        matchLabels:
                          kubernetes.io/metadata.name: monitoring
                  ports:
                    - protocol: TCP
                      port: 15008
```
Keep existing inner rules unchanged.

- [x] **Step 2: Create `istio-authorizationpolicy-rustfs.yaml`**

```yaml
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: rustfs-allow
  namespace: rustfs
spec:
  selector:
    matchLabels:
      app.kubernetes.io/name: rustfs
  action: ALLOW
  rules:
    - to:
        - operation:
            ports: ["9000", "9001"]
    - from:
        - source:
            principals:
              - cluster.local/ns/rustfs/sa/rustfs
---
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: rustfs-metrics-allow
  namespace: rustfs
spec:
  selector:
    matchLabels:
      app: rustfs-metrics
  action: ALLOW
  rules:
    - from:
        - source:
            principals:
              - cluster.local/ns/rustfs/sa/rustfs
      to:
        - operation:
            ports: ["4318"]
    - from:
        - source:
            principals:
              - cluster.local/ns/monitoring/sa/prom-kp-prometheus
      to:
        - operation:
            ports: ["8889"]
```
The RustFS peer rule intentionally has no `to.ports`, matching the existing all-ports peer NP; the two from-less LAN ports remain `9000`/`9001`.

- [x] **Step 3: Render assert and validate/commit/PR**

```bash
git add application.rustfs.yaml istio-authorizationpolicy-rustfs.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
sh .ci/validate-helm.sh
# Render rustfs 1.1.0 with app values and assert:
# - ServiceAccount/rustfs renders automountServiceAccountToken: false
# - ServiceAccount/rustfs-metrics exists; metrics Deployment pod uses SA rustfs-metrics, automount false
# - StatefulSet has no pod-template rollout annotation added; AP selectors match pod labels
# - transitional NP shapes exact (15008 outer-only + link-local 9000; metrics 15008 rules)
git commit -m "feat(istio): pre-stage rustfs identities and policies"
```

- [x] **Step 4: Orchestrator pre-capture controlled eviction round (first of two rounds)**

After merge/sync, APs accepted; verify SA `rustfs` automount false, metrics pod uses new SA/automount false, metrics Deployment rolled; verify transitional NP shapes; do not use StatefulSet rolling update. For `n` in `0 1 2 3`:
- Confirm no node drain/kured/upgrade concurrent; all 4 RustFS pods Ready; `rustfs_cluster_health_drives_offline_count{namespace="rustfs"}` == 0; replication queue `rustfs_replication_average_queued_count{namespace="rustfs"}` quiet; successful S3 write probe via writable consumer Job using Secret `s3-sleep-capture` in `sleep-analyzer` (object under `sleep-recordings/snapshots/phase3a-probe-...`, delete object and Job; never echo credentials); record pre-eviction state.
- Evict one pod through the eviction API, for example:
  ```bash
  kubectl create --raw "/api/v1/namespaces/rustfs/pods/rustfs-${n}/eviction" -f - <<EV
{"apiVersion":"policy/v1","kind":"Eviction","metadata":{"name":"rustfs-${n}","namespace":"rustfs"}}
EV
  ```
  Do not `kubectl delete` via a StatefulSet rollout. Wait new pod Ready, wait `drives_offline_count == 0`, confirm replication quiet and successful S3 write probe before next.
- Verify new pod has no kube-api-access projected volume (`kubectl get pod <pod> -o json` volume names must not contain `kube-api-access`); old token gone.
If any gate fails, stop and rollback/reassess before capture. Record evidence/timestamps.

---

### Task 11: Label `rustfs` namespace, capture RustFS + metrics, forced fresh connections, and mandatory reconcile evidence

**Files:**
- Modify: `namespace.rustfs.yaml`

**Interfaces:**
- Consumes: Task 10 prep + pre-capture evictions.
- Produces: namespace ambient label; 4 RustFS pods + metrics captured; second controlled eviction round; replication/metrics/object I/O evidence; mandatory Sync-hook/CronJob capture+completion; ready for Task 12.

- [x] **Step 1: Add namespace label**

```yaml
apiVersion: v1
kind: Namespace
metadata:
  labels:
    kubernetes.io/metadata.name: rustfs
    istio.io/dataplane-mode: ambient
  name: rustfs
```

- [x] **Step 2: Validate/commit/PR**

```bash
git add namespace.rustfs.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "feat(istio): label rustfs namespace for ambient capture"
```

- [x] **Step 3: Orchestrator live capture verification and second controlled eviction round**

After sync:
- Immediately confirm four drives online (`rustfs_cluster_health_drives_offline_count == 0`), replication queue quiet, all 4 RustFS pods + `rustfs-metrics` captured (`redirection=enabled`), no `allowedSourcePrefixes`; if peer traffic shows persistent instability, roll back before evictions.
- Restart `rustfs-metrics` pod to force fresh OTLP/scrapes; verify metrics target up, OTLP metrics arrive.
- Perform controlled eviction of all four RustFS pods one at a time again with the same per-pod gates as Task 10 Step 4 (four drives online/replication quiet/S3 write before each; wait Ready/drives online/write after each). This closes all pre-capture peer/client connections; stop/rollback on any failed gate. Record timestamps.
- Verify timestamped ztunnel allowed evidence for peer `rustfs`→9000, `rustfs`→metrics 4318, `prom-kp-prometheus`→metrics 8889 (plus connection state/metrics for still-open flows); `rustfs-allow`/`rustfs-metrics-allow` accepted exact rules; no AP ipBlocks.
- Object I/O and replication:
  - authorized writable client (`s3-sleep-capture` or temporary probe with writable consumer credentials; never print secrets) does fresh PUT/GET to `s3://sleep-recordings/snapshots/...`, including a representative large PUT/read while watching ztunnel capacity; `sleep-web` read-only GET to `sleep-results` succeeds; LAN endpoint check succeeds.
  - PUT an object into a replicated bucket (`sleep-recordings` or `sleep-private`, never `sleep-results`), verify `rustfs_replication_average_queued_count` drains/quiets and object arrives at target; record.
- Mandatory short-lived RustFS evidence:
  - Confirm `rustfs-config` Application is Synced/Healthy and OpenTofu state baseline clean; trigger a `rustfs-config` sync only if no Sync-hook run occurs during window; verify both Sync-hook Jobs (`rustfs-config-reconcile`, `rustfs-vmubthh01-config-reconcile`) have pod captured (`redirection=enabled`) and Job completed/succeeded; in-cluster hook reaches HA endpoint; off-site hook reaches vmubthh01.
  - For each CronJob (`rustfs-config-reconcile`, `rustfs-vmubthh01-config-reconcile`), wait for next natural run or create one Job from the CronJob only after confirming no active Job and clean baseline; verify captured+completed; delete manual trigger Job; ensure no overlapping manual/scheduled applies.
- KSM expected/captured diffs empty, alerts quiet, capacity gate, probes pass; NP `rustfs` and `rustfs-metrics` still present until Task 12.

---

### Task 12: Remove RustFS NetworkPolicies and verify final RustFS state/negative matrix

**Files:**
- Modify: `application.rustfs.yaml` (remove both NP manifests from `extraManifests`)

**Interfaces:**
- Consumes: Task 11 verified capture.
- Produces: no RustFS NPs; final RustFS state verified (negative metrics tests, object/replication/probes).

- [x] **Step 1: Remove both NP documents from `application.rustfs.yaml` `extraManifests`**

Delete the `NetworkPolicy/rustfs` and `NetworkPolicy/rustfs-metrics` YAML documents (including their comments indicating NPs are retired; update surrounding comment). Keep APs in root file and all other extraManifests unchanged.

- [x] **Step 2: Validate/commit/PR**

```bash
git add application.rustfs.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
sh .ci/validate-helm.sh
git commit -m "chore(istio): retire rustfs network policies"
```

- [x] **Step 3: Orchestrator live cleanup verification**

Verify `kubectl -n rustfs get networkpolicy` empty (unless unrelated); all pods still captured; APs accepted; probes pass; S3 fresh read/write/delete via writable client, `sleep-web` read-only, large PUT/read within ztunnel capacity; replication queue quiet/target object present; metrics target up/OTLP fresh; both Sync-hook/CronJob evidence retained. Negative matrix: unauthorized caller to RustFS metrics 4318/8889 denied; wrong meshed SA to metrics denied; NATS-style unauthorized direct calls? For RustFS 9000/9001 from-less by design (record as LAN-open accepted, not a denial expectation); unauthorized to metrics only; KSM diffs empty; alerts quiet; capacity gate.

---

### Task 13: Pre-stage `projectcontour` `contour` AuthorizationPolicy

**Files:**
- Create: `istio-authorizationpolicy-contour.yaml`

**Interfaces:**
- Consumes: existing 3 projectcontour APs (`envoy-allow-all`, `python-envoy-authz-allow`, `otel-collector-allow`) and SA contour.
- Produces: AP `contour-allow` accepted while contour unmeshed; ready for Task 14 label capture.

- [x] **Step 1: Create `istio-authorizationpolicy-contour.yaml`**

```yaml
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: contour-allow
  namespace: projectcontour
spec:
  selector:
    matchLabels:
      app: contour
  action: ALLOW
  rules:
    - from:
        - source:
            principals:
              - cluster.local/ns/projectcontour/sa/envoy
      to:
        - operation:
            ports: ["8001"]
```

- [x] **Step 2: Validate/commit/PR and live prep**

```bash
git add istio-authorizationpolicy-contour.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "feat(istio): pre-stage contour authorization policy"
```
After merge/sync verify `contour-allow` `ZtunnelAccepted=True`, exact rules/no ipBlocks/no 15008; contour pods still unmeshed; existing 8 ambient pods and 3 APs unchanged; routes healthy.

---

### Task 14: Label `projectcontour` namespace, capture `contour`, and force fresh xDS connections

**Files:**
- Modify: `vendored/contour/kustomization.yaml`

**Interfaces:**
- Consumes: Task 13 AP; existing Envoy boundary/pod labels and 8 ambient pods; certgen Replace+Force behavior.
- Produces: namespace ambient label via kustomize patch; contour 2 pods + existing 8 captured; certgen run captured; fresh xDS evidence via sequential contour restarts and Envoy admin; ready for Task 15 pod-label cleanup.

- [x] **Step 1: Add namespace label patch to `vendored/contour/kustomization.yaml`**

Add a strategic-merge patch under `patches:`:
```yaml
  - target:
      kind: Namespace
      name: projectcontour
    patch: |-
      apiVersion: v1
      kind: Namespace
      metadata:
        name: projectcontour
        labels:
          istio.io/dataplane-mode: ambient
```
Do not edit `vendored/contour/base/contour.yaml`.

- [x] **Step 2: Render/validate/commit/PR**

```bash
kubectl kustomize vendored/contour > /tmp/contour-rendered.yaml
# verify Namespace projectcontour has label istio.io/dataplane-mode: ambient and Envoy annotation/label preserved
git add vendored/contour/kustomization.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "feat(istio): label projectcontour namespace for ambient capture"
```

- [x] **Step 3: Orchestrator live capture verification and fresh xDS round**

After merge/sync:
- Verify namespace label live, all 10 Running projectcontour pods captured (contour 2 + Envoy 5 + authz 2 + otel 1), no `allowedSourcePrefixes`; 4 APs (existing 3 + `contour-allow`) accepted; contour AP exact Envoy→8001; no ingress NP in namespace.
- Certgen Job runs on this sync (`Replace=true,Force=true`): verify its pod was captured (`redirection=enabled`) and Job completed; verify xDS connectivity/cert rotation survives.
- Force fresh xDS connections: sequentially restart both `contour` replicas (delete/restart one, wait Ready, then the other) so no Envoy remains on an old xDS connection. Verify every Envoy pod after the restarts via its admin port 9001 (port-forward each Envoy pod, e.g. `kubectl -n projectcontour port-forward pod/<envoy> 19001:9001` with trap cleanup): `curl -fsS http://127.0.0.1:19001/stats | rg 'cluster_manager.cds.control_plane.connected_state|http.ingress_http.rds.ingress_http.control_plane.connected_state|cluster.projectcontour_contour_8001.update_(success|rejected)'` must show CDS/RDS connected state 1 and no rejected updates, and `envoy_cluster_update_success{envoy_cluster_name="projectcontour_contour_8001"}` must advance (port 8002 `/stats/prometheus`). Do not rely on Envoy route health alone; also verify timestamped ztunnel allowed evidence `projectcontour/sa/envoy`→`contour` `8001`. Record admin output/time. No ephemeral/exec mutation of Envoy pods is needed.
- Verify all HTTPProxy route health checks and actual sample route (e.g. Papra/sleep-web HTTPProxy) succeed; other 8 ambient pods remain captured; KSM expected/captured diffs empty; alerts quiet; capacity gate; no Prometheus scrape regression (none exists for contour 8000).

---

### Task 15: Remove projectcontour pod ambient labels and verify all 10 pods remain captured

**Files:**
- Modify: `vendored/contour/patch-envoy-daemonset.yaml`
- Modify: `python-envoy-authz.yaml`
- Modify: `application.otel-collector-contour.yaml`

**Interfaces:**
- Consumes: Task 14 verified namespace capture and contour AP.
- Produces: all 4 projectcontour ambient labels removed from pod templates; Envoy boundary/annotation and 3 existing APs preserved; all 10 pods remain captured through rollouts; fresh xDS verified after cleanup sync/certgen rotation; final projectcontour state.

- [x] **Step 1: Remove pod-level ambient labels**

- `vendored/contour/patch-envoy-daemonset.yaml`: remove `labels: istio.io/dataplane-mode: ambient` from pod template labels; keep `annotations: ambient.istio.io/bypass-inbound-capture: "true"` and all other fields.
- `python-envoy-authz.yaml`: remove `istio.io/dataplane-mode: ambient` from pod template labels (line under pod template labels); keep SA/automount and all else.
- `application.otel-collector-contour.yaml`: remove `podLabels: { istio.io/dataplane-mode: ambient }` block; keep `serviceAccount.automountServiceAccountToken: false` and all else.

- [x] **Step 2: Render/validate/commit/PR**

```bash
kubectl kustomize vendored/contour > /tmp/contour-rendered.yaml
# assert no pod template istio.io/dataplane-mode ambient remains in vendored/contour output,
# but Envoy annotation ambient.istio.io/bypass-inbound-capture: "true" remains.
git add vendored/contour/patch-envoy-daemonset.yaml python-envoy-authz.yaml application.otel-collector-contour.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
sh .ci/validate-helm.sh
git commit -m "chore(istio): remove projectcontour pod ambient labels"
```

- [x] **Step 3: Orchestrator live cleanup verification**

After sync/rollouts (Envoy DaemonSet maxSurge2/maxUnavailable0; authz/otel RollingUpdate):
- Verify all 10 pods remain captured (`redirection=enabled`), namespace label still present; existing 3 APs + `contour-allow` accepted; Envoy boundary annotation true; no pod template ambient labels remain in live pod specs/labels (existing live pods may retain label until rolled, confirm rolled pods clean).
- Certgen re-runs on this sync; verify captured/completed and verify xDS survives certificate rotation. Repeat sequential restart of both contour replicas and verify every Envoy admin CDS/RDS connected state 1 and `cluster.projectcontour_contour_8001.update_rejected` 0 via the port-9001 admin stats, plus timestamped ztunnel allowed evidence for Envoy→contour 8001 after cleanup.
- Verify HTTPProxy route health and sample requests; KSM diffs empty; alerts quiet; capacity gate; negative matrix: wrong meshed SA to contour 8001 denied, unmeshed/plaintext caller (probe `istio.io/dataplane-mode: none`) to contour 8001 denied, plus prior Papra/Docling/sleep/NATS/RustFS spot checks; cleanup probe Jobs.

---

### Task 16: Final Phase 3A audit, normative runbook clarification, and close-out PR

**Files:**
- Modify: `docs/istio-ambient-runbook.md`
- Modify: `docs/superpowers/specs/2026-12-25-istio-ambient-rollout-completion-phase-3a-new-namespaces-design.md` (status/implemented note)
- Modify: `docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-design.md` (status/Phase 4 audit wording)
- Modify: `docs/superpowers/plans/2026-12-25-istio-ambient-rollout-completion-phase-3a-new-namespaces.md` (status checkboxes/execution record)

**Interfaces:**
- Consumes: Tasks 1–15 complete and merged; all live evidence collected.
- Produces: final Phase 3A runbook section 11; normative runbook clarification (Decision 8) for outbound-only workloads and egress-only NPs; high-level/spec/plan statuses; final audit evidence with exact live counts.

- [x] **Step 1: Run final read-only audit and record evidence in PR**

Run final audit after all Tasks 1–15 merged and stable:
- 55/55 (or current) Applications Synced/Healthy; 8 namespace ambient labels (`immich`, `weknora`, `thanos`, `papra`, `sleep-analyzer`, `nats`, `rustfs`, `projectcontour`); 40 APs all `ZtunnelAccepted=True`, zero source ipBlocks, zero 15008 in AP rules; 10 NPs (6 deleted: nats, rustfs, rustfs-metrics, allow-contour-to-sleep-web, deny-ingress, chart papra; 1 added papra-egress; docling retained egress-only; 7 unrelated unmeshed/boundary NPs remain); 75 Running ambient pods steady state (excluding transient Jobs/movers) with expected/captured exact set; zero paired inner+15008 NP rules; zero AP source ipBlocks; KSM intent/captured UID diffs empty on both prom-kp replicas; alerts quiet; ztunnel capacity within thresholds; all negative matrix results and fresh-connection timestamped evidence recorded; short-lived evidence (Papra mover, both RustFS Sync-hook/CronJob instances, Contour certgen label/cleanup runs) recorded; Prometheus targets healthy; NATS streams R3/leader 1/targets up; RustFS 4/4 EC:2, replication quiet, object I/O and metrics up; projectcontour all 10 captured, Envoy xDS connected, HTTPProxy routes healthy.
- Confirm no `NetworkPolicy` in `papra` with ingress; `papra-egress` and docling egress-only exact; `projectcontour/contour-allow` exact; NATS/RustFS from-less rules exact per spec.

- [x] **Step 2: Update runbook and normative rules**

Add runbook section 11 "Phase 3A first new-namespace group" with scope/order, PR ledger, final identities/policies, per-namespace evidence, forced-connection evidence, capacity, accepted limitations, rollback, deferred handoff. In runbook "NetworkPolicy and AuthorizationPolicy pattern" rules/table and final-audit definition, apply Decision 8:
- captured workload with no inbound listeners = documented outbound-only relying on mesh-wide default deny; no empty allow-all/pod ALLOW policy required;
- meshed workloads have no ingress NWP; egress-only NWP allowed where existing (`papra`/`docling`) under design rule 5;
- final audit requires every enrolled workload either ingress ALLOW policy or documented outbound-only; NPs selecting enrolled workloads are egress-only or boundary; unmeshed workloads keep rule 4a ingress NPs; no transitional NP remains.
Update high-level design status to note Phases 0–3A complete (Phase 3B next) and Phase 4 audit wording consistent with this clarification; update Phase 3A spec status `implemented (date)` and plan checkboxes/status/execution record. Keep historical Phase 0–2 sections intact.

- [x] **Step 3: Validate docs and open close-out PR**

```bash
git add docs/istio-ambient-runbook.md docs/superpowers/specs/2026-12-25-istio-ambient-rollout-completion-phase-3a-new-namespaces-design.md docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-design.md docs/superpowers/plans/2026-12-25-istio-ambient-rollout-completion-phase-3a-new-namespaces.md
git diff --cached --check
# verify all local Markdown links exist (same link checker used for audit PRs)
sh .ci/validate.sh
git commit -m "docs(istio): record Phase 3A new-namespace completion"
```
PR body: docs-only final audit/close-out, links to spec/plan, record PR ledger and live audit timestamp. Do not touch manifests in this close-out task.

## Notes for the executor

- Tasks 1–15 are manifest/live tasks; Task 16 is docs-only. Every task PR references both spec and plan paths and records the live evidence required by the task; do not claim success from static diff alone.
- If a chart render differs from expectations, stop before merging prep PR and update the design spec (and this plan if needed) before continuing.
- A failed RustFS/NATS gate is a rollback trigger, not a reason to widen policy; preserve SAs/assignments and follow the rollback order in the spec/Global Constraints.
- Keep all short-lived capture evidence timestamped and tied to the exact Job/mover UID; do not close over an unobserved required workload.
- If `projectcontour` certgen rotates xDS certificates on every sync, expect it on label/cleanup/revert; verify fresh xDS after every sync that changes projectcontour.

## Execution record (2026-12-26)

Status: complete. Tasks 1–16 executed in order; each task PR was merged with
ArgoCD Synced/Healthy and live verification before the next started. No
rollback was triggered.

### PR ledger

- papra: prep #2008 (`63d545a`), capture #2010 (`e62f6df`), cleanup #2014
  (`8133cb7`).
- sleep-analyzer: prep #2018 (`253bad0`), capture #2020 (`1abf851`), cleanup
  #2021 (`073943e`).
- nats: prep #2024 (`6a40fd3`) plus fix #2025 (`17d159b`, added
  `rollingUpdate: null` for OnDelete — live ArgoCD `ComparisonError`),
  capture #2026 (`319cc03`), cleanup #2027 (`50297c4`) plus fix #2028
  (`11e835d`, restored explicit RollingUpdate — the chart base omits
  `updateStrategy`).
- rustfs: prep #2029 (`72c18db`), capture #2031 (`7cf1035`), cleanup #2034
  (`935d4d8`).
- projectcontour: contour-AP prep #2035 (`4278fb9`), capture #2036
  (`c4b9d92`), cleanup #2037 (`1039d01`).
- Task 16 close-out: the docs-only PR recording this execution record, the
  runbook section 11, and the spec statuses.

### Chart path corrections (Tasks 7/9)

The NATS chart values path is `statefulSet.merge.spec.updateStrategy`; use
`{type: OnDelete, rollingUpdate: null}` for OnDelete and explicit
`{type: RollingUpdate, rollingUpdate: {maxUnavailable: 1, partition: 0}}` to
restore RollingUpdate, because the chart base omits `updateStrategy`. The
spec and this plan were corrected accordingly before the affected PRs merged.

### Final audit (2026-12-26T04:10Z)

- 56/56 Applications Synced/Healthy — 55 baseline plus the `gickup` app from
  unrelated PR #2000 (not a Phase 3A change).
- 8 namespace ambient labels (`immich`, `nats`, `papra`, `projectcontour`,
  `rustfs`, `sleep-analyzer`, `thanos`, `weknora`); 75 Running ambient pods,
  expected == captured (papra 2, sleep-analyzer 5, nats 4, rustfs 5,
  projectcontour 10 in the Phase 3A group).
- 40 AuthorizationPolicies, all `ZtunnelAccepted=True`; zero source
  `ipBlocks`; zero `15008` entries in AP rules.
- NetworkPolicies: 11 live versus 10 expected from the Phase 3A baseline —
  the extra `gickup/deny-ingress` was added by the unrelated PR #2000 and is
  not a Phase 3A change. Group-1 end state: `papra` keeps only its two
  egress-only NetworkPolicies (`papra-egress`, `docling` DNS egress);
  `sleep-analyzer`, `nats`, `rustfs`, and `projectcontour` have none.
  Remaining: argocd 5, `weknora/weknora-frontend` boundary,
  `woodpecker/buildkitd` + `woodpecker/rustfs`. Zero NP `ipBlock` rules;
  zero paired inner-port + `15008` NP rules.
- KSM intent/captured UID diffs empty on both `prom-kp` replicas;
  `IstioPodNotCaptured`, `IstioPolicyDenials`, and the Nats/Rustfs/Papra/
  SleepAnalyzer alert families quiet; ztunnel 8/8 ready with max CPU ~127m
  and memory ~81Mi (limits 500m/512Mi).
- Short-lived capture evidence: papra VolSync mover `volsync-src-papra-wpj44`
  captured + Succeeded; both RustFS Sync-hook and CronJob reconcile instances
  captured (ztunnel logs; completed pods drop the redirection annotation) and
  completed; contour certgen captured on label/cleanup syncs.
- Per-namespace evidence, accepted limitations, rollback order, and the
  deferred Phase 3B handoff: `docs/istio-ambient-runbook.md` section 11
  (the durable record; the Task 16 session evidence file under the plan's
  `.superpowers` SDD directory holds the raw audit output).
