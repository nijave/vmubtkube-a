# Istio ambient roll-out completion — Phase 1 (shared callers) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Enroll the Phase 1 shared callers (CNPG operator; both Prometheus instances; Grafana; the five OTel pipeline components; Alertmanager) in ambient mode one at a time, replacing every Phase 1 PodCIDR `AuthorizationPolicy` allowance with ServiceAccount principals or an explicit design rule 2 LAN exception, and delete the 11 Phase 1 ingress `NetworkPolicy` objects (10 transitional destination NPs plus the trace connector's own NP).

**Architecture:** Pod-level `istio.io/dataplane-mode: ambient` on the named workloads. Each caller gets a policy-only pre-stage PR first, including destination `15008` NetworkPolicy rules and, for OTel, the connector SA split, connector NP `15008`/link-local rules, projectcontour automount off, and router `15008` rule; capture PRs are label-only. Destination and connector-own `15008` rules are pre-staged because the root Application `vmubtkube-a`, `cnpg`, `immich`, `thanos`, and the chart Applications (`kube-prometheus`, `otel-collector`, `otel-collector-contour`, `otel-logs-daemonset`) sync independently; pre-staging the connector's own NP rules also keeps rollback label-only while old captured pods drain. Prometheus-ext and the trace connector use their existing/new dedicated SAs; every other workload keeps its existing SA and justified automount setting. LAN-serving ports stay open under design rule 2; metrics/admin/peer ports are principal-only. After all captures are verified, one retirement PR removes the remaining `ipBlock` rules (replacing the two LAN-serving Thanos ports with from-less design rule 2 rules) and deletes the 11 Phase 1 NetworkPolicies. No namespace is labeled; `barman-cloud` and the rest of `monitoring` are deferred.

**Tech Stack:** Istio 1.32.2 ambient (ztunnel, AuthorizationPolicy, istio-cni), Kubernetes 1.37.3+, Calico 3.33.1 IPIP, CloudNativePG 1.31.0, kube-prometheus-stack 96.9.1 (Prometheus Operator `ext` CR), OpenTelemetry Collector chart 0.185.0, ArgoCD Applications, kustomize, yq, jq, Helm, kubeconform, pluto, promtool.

**Spec:** `docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers-design.md`

> **Status: complete (2026-12-23).** The Istio PRs from #1893 to #1922 delivered all 17 tasks; the audit evidence is in section 9 of the runbook. A ticked rollback step means its instructions are recorded. No rollback was run.
>
> **State note:** Baseline observations are from the 2026-12-22 read-only audits immediately after Phase 0: 34 Running ambient pods, 0 namespace labels, 21 AuthorizationPolicies all `ZtunnelAccepted=True`, and 11 Phase 1 ingress NetworkPolicies (10 transitional destination NPs plus the trace connector's own NP). Counts are dated observations (Thanos HPAs, DaemonSet node count, and restart timing can change them); verify full live pod UID sets and never fail solely because a count differs unless a caller is missing or uncaptured.
>
> **Rule references:** `design rule N` means the high-level design's Decision rules; `runbook pattern rule N` means the numbered rules in `docs/istio-ambient-runbook.md`.

## Global Constraints

- **Scope is Phase 1 only.** Callers in scope: CNPG operator (`cnpg-system`), `prometheus-ext` and `prometheus-prom-kp-prometheus`, `prom-grafana`, OTel gateway/connector/central collector/projectcontour collector/otel-logs, and Alertmanager. Out of scope: `barman-cloud`, `monitoring` and `cnpg-system` namespace labels, `hyperdx-otel-collector`, `rustfs` metrics sidecar, `weknora`/`woodpecker` CNPG enrollment, Phases 2–4, waypoints, L7 policy, sidecars, `PeerAuthentication`, egress policy, and changes to the Phase 0 capture alert.
- **One PR per task.** Branch each task from current `origin/main` in an isolated worktree; open its PR; do not start the next task until the previous PR is merged, ArgoCD is Synced/Healthy, and live verification passes. The spec and this plan must be merged before implementation Task 1 (assert both exist at task start). Never push to `main`.
- **Git hygiene:** preserve unrelated working-tree changes; stage explicit paths only (`git add <path>...`); never use blanket `git add`; run `git diff --cached --check` before committing. Controller/orchestrator commits; implementers do not commit or push.
- **Policy-before-capture (design rule 9):**
  1. Pre-stage AuthorizationPolicy changes, destination ingress-NetworkPolicy `15008` rules, and the trace connector's own NP `15008`/link-local rules in a policy-only PR and wait for ArgoCD sync. They are inert while the caller/target is uncaptured; pre-staging avoids cross-Application sync races and keeps capture rollback to the label change.
  2. Capture the caller in a separate PR: add the ambient pod-template label so the workload rolls. Connector NP rules are already pre-staged; this is a justified refinement of design rule 9 step 2 because the connector NP selects connector pods regardless of ambient enrollment, so reverting the capture PR must not strip `15008`/`13133` from still-captured replicas. Reverting that PR is the capture rollback; pre-staged rules stay until retirement.
  3. After all Phase 1 captures pass, one retirement PR removes Phase 1 PodCIDR rules and deletes the 11 Phase 1 NetworkPolicies. Do not remove an ALLOW policy or SA while the workload remains captured.
  4. Never add a new PodCIDR `ipBlock` or a paired inner-port+`15008` NetworkPolicy rule. Keep existing `ipBlock` rules until the retirement PR as rollback fallback.
- **No namespace labels:** keep `monitoring`, `cnpg-system`, and every other namespace unlabeled in Phase 1. Keep `barman-cloud` unmeshed.
- **Port semantics:** AuthorizationPolicy ports are workload ports after Service DNAT (`9443` for CNPG webhook `443`, `3000` for Grafana `443`, `5140` for syslog `514`). Design rule 2 LAN ports use a rule with `to.operation.ports` and no `from`; metrics/admin/peer ports use principals only. Kubelet probes are link-local `169.254.7.127/32` and bypass ztunnel; only NetworkPolicies need explicit link-local rules.
- **Validation gates:** stage explicit file paths before running validators (`.ci/validate.sh` uses `git ls-files`). For every manifest change run `sh .ci/validate.sh` and `sh .ci/validate-pluto.sh`; for Helm values/chart changes (`application.kube-prometheus.yaml`, `application.otel-collector.yaml`, `application.otel-collector-contour.yaml`, `application.otel-logs-daemonset.yaml`) also run `sh .ci/validate-helm.sh`; run yq/jq assertions for every edited policy, selector, port and label. Local Helm 3.14.3 has a known pre-existing failure confined to the untouched `immich/application.immich.yaml` chart render (external schema `$ref`, see the values comment there); if that is the sole failure, record it and rely on CI `validate-helm` (no local SKIP mechanism exists). No PrometheusRule changes are expected; do not modify `.ci/test/prom-rules/` except if a new rule is added (none in this phase).
- **No secrets / safe evidence:** never print, save, or paste certificates, private keys, tokens, or Secret values. Never print the full ztunnel `config_dump` (it contains workload certificates); always filter with jq to namespaces/names/ServiceAccounts/protocols only. Port-forwards must use a PID/trap cleanup. Probe Jobs are only allowed with explicit human approval, must use the Job-owned helper in `docs/superpowers/plans/2026-12-20-istio-ambient.md` (never-true readinessGate, `automountServiceAccountToken: false`, bounded deadline, foreground cleanup), and must be deleted by label in a trap; treat failed scheduling/image/command execution as inconclusive, not a denial. Record the actual denial layer (destination ztunnel vs Calico), never assume it.
- **Live safety:** verify `kubectl config current-context` is `kubernetes-admin@kubernetes` before every live step; if different, stop and report. Do not mutate CNPG Clusters or other resources except the specified manifest/rollout changes; dry-run server checks are allowed. Check `IstioPodNotCaptured` / `ALERTS` on both Prometheus replicas after every capture; wait for the 5m `for` window and rollout stabilization before declaring success. Run the ztunnel capacity check after Tasks 4, 6, 11, 12, 14, and 16 and in the final audit; stop and roll back if sustained CPU > 0.4 cores, memory > 400Mi, or sustained throttling appears.
- **Rollback:** strict reverse of the captured order (retirement → Alertmanager → otel-logs → projectcontour collector → central collector → connector → gateway → Grafana → prometheus-kp → prometheus-ext → CNPG operator). Keep pre-staged policies until all dependent workloads are unmeshed. Reverting the retirement PR restores only the original PodCIDR rules and NPs, not IP fallbacks for destinations newly introduced by Phase 1. Selective rollback must first roll back (or restore plaintext allowance for) every still-captured dependent caller: `prom-kp-prometheus` (Alertmanager, OTel gateway/collector/logs/connector), `prometheus-ext`/`prom-grafana` (Alertmanager), and `otel-agent-gateway` (connector). Verify restored policies and NetworkPolicies live before rolling back a caller; when in doubt follow strict reverse order. After retirement, a caller cannot leave the mesh until its IP rule or design rule 2 port is restored first.

## Common verification recipes

Run from the task worktree; substitute namespaces/labels as noted.

```bash
# Context + ArgoCD
kubectl config current-context                 # expect kubernetes-admin@kubernetes
kubectl -n argocd get application <app> -o jsonpath='{.status.sync.status}{"\t"}{.status.health.status}{"\n"}'

# Pod capture/identity/automount snapshot (never Secrets)
kubectl -n <ns> get pods -l <selector> -o json | jq -r '.items[] |
  [.metadata.name,.metadata.uid,.spec.serviceAccountName,
   (.spec.automountServiceAccountToken|tostring),
   (.metadata.labels["istio.io/dataplane-mode"]//"-"),
   (.metadata.annotations["ambient.istio.io/redirection"]//"missing"),
   (.metadata.annotations["cni.projectcalico.org/allowedSourcePrefixes"]//"none")] | @tsv'

# Filtered ztunnel identity dump (NEVER print/save the full config_dump)
ZT=$(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
kubectl -n istio-system port-forward "pod/$ZT" 15000:15000 >/tmp/ztunnel-pf.log 2>&1 &
ZTPF=$!; trap 'kill "$ZTPF" 2>/dev/null || true; rm -f /tmp/ztunnel-pf.log' EXIT
sleep 2
curl -fsS http://127.0.0.1:15000/config_dump \
  | jq -r '.workloads[] | select(.namespace == "<ns>") |
      [.namespace,.name,.serviceAccount,.protocol] | @tsv' | sort
kill "$ZTPF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/ztunnel-pf.log

# Capture alert / KSM UID check via Prometheus port-forward (trap cleanup)
kubectl -n monitoring port-forward pod/prometheus-prom-kp-prometheus-0 19090:9090 >/tmp/prom-pf.log 2>&1 &
PF=$!; trap 'kill "$PF" 2>/dev/null || true; rm -f /tmp/prom-pf.log' EXIT
sleep 1
curl -fsSG http://127.0.0.1:19090/api/v1/query \
  --data-urlencode 'query=ALERTS{alertname="IstioPodNotCaptured"}' | jq '.data.result | length'
curl -fsSG http://127.0.0.1:19090/api/v1/query \
  --data-urlencode 'query=count(up == 1)' | jq -r '.data.result[0].value[1]'
kill "$PF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/prom-pf.log

# ztunnel CPU/throttling/memory headroom (limits: 500m CPU / 512Mi).
# Require every desired ztunnel pod; empty/different counts are inconclusive failures.
# Sustained means two samples 5m apart over threshold or any 10m throttling rate > 0.
ZT_EXPECTED=$(kubectl -n istio-system get ds ztunnel -o jsonpath='{.status.desiredNumberScheduled}')
kubectl -n istio-system top pods -l app=ztunnel
kubectl -n monitoring port-forward pod/prometheus-prom-kp-prometheus-0 19090:9090 >/tmp/prom-pf.log 2>&1 & PF=$!
trap 'kill "$PF" 2>/dev/null || true; rm -f /tmp/prom-pf.log' EXIT
sleep 1
curl -fsSG http://127.0.0.1:19090/api/v1/query \
  --data-urlencode 'query=sum by (pod) (rate(container_cpu_usage_seconds_total{namespace="istio-system",container="istio-proxy",pod=~"ztunnel-.*"}[10m]))' \
  | jq -e --argjson n "$ZT_EXPECTED" '(.status=="success") and (.data.result|length)==$n and all(.data.result[]; (.value[1]|tonumber) <= 0.4)' >/dev/null \
  || { echo "ztunnel CPU threshold/count failed"; false; }
curl -fsSG http://127.0.0.1:19090/api/v1/query \
  --data-urlencode 'query=sum by (pod) (rate(container_cpu_cfs_throttled_periods_total{namespace="istio-system",pod=~"ztunnel-.*"}[10m]))' \
  | jq -e --argjson n "$ZT_EXPECTED" '(.status=="success") and (.data.result|length)==$n and all(.data.result[]; (.value[1]|tonumber) == 0)' >/dev/null \
  || { echo "ztunnel throttling detected"; false; }
curl -fsSG http://127.0.0.1:19090/api/v1/query \
  --data-urlencode 'query=max by (pod) (container_memory_working_set_bytes{namespace="istio-system",container="istio-proxy",pod=~"ztunnel-.*"}) / 1024 / 1024' \
  | jq -e --argjson n "$ZT_EXPECTED" '(.status=="success") and (.data.result|length)==$n and all(.data.result[]; (.value[1]|tonumber) <= 400)' >/dev/null \
  || { echo "ztunnel memory threshold/count failed"; false; }
kill "$PF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/prom-pf.log

# Per-replica Prometheus remote-write health (inside each pod port-forward).
# Required series must be nonempty; fail on any 5m failed/retried increase, or stale sent timestamp.
curl -fsSG "http://127.0.0.1:$port/api/v1/query" \
  --data-urlencode 'query=increase(prometheus_remote_storage_samples_failed_total[5m])' \
  | jq -e '(.status=="success") and (.data.result|length)>0 and all(.data.result[]; (.value[1]|tonumber)==0)' >/dev/null
curl -fsSG "http://127.0.0.1:$port/api/v1/query" \
  --data-urlencode 'query=increase(prometheus_remote_storage_samples_retried_total[5m])' \
  | jq -e '(.status=="success") and (.data.result|length)>0 and all(.data.result[]; (.value[1]|tonumber)==0)' >/dev/null
curl -fsSG "http://127.0.0.1:$port/api/v1/query" \
  --data-urlencode 'query=time() - prometheus_remote_storage_queue_highest_sent_timestamp_seconds' \
  | jq -e '(.status=="success") and (.data.result|length)>0 and all(.data.result[]; (.value[1]|tonumber)<120)' >/dev/null
curl -fsSG "http://127.0.0.1:$port/api/v1/query" \
  --data-urlencode 'query=prometheus_remote_storage_samples_pending' \
  | jq -e '(.status=="success") and (.data.result|length)>0' >/dev/null
```

Assertion convention: shell assertions use `false` instead of `exit 1` so an interactive verification shell is not closed; stop and fix on any failed assertion.

For per-Prometheus target checks, port-forward each pod on a unique local port (`prometheus-prom-kp-prometheus-0`, `-1`, `prometheus-ext-0`, `-1`) and save `/api/v1/targets`; check individual health and missing targets against the independently derived expected inventory below. For Thanos tenant checks, use a temporary port-forward to `svc/thanos-query` (trap cleanup); query `up{cluster=...}` with `dedup=false` and require both `prometheus_replica` writers with freshness below 600s (for `vmubtkube-a` and `ext`) (the `docker01` tenant was retired on 2026-12-23; do not expect data from it). The `26` target figure is only the original Phase 0 destination regression subset; do not use it as the current meshed-target count.

### Independent Phase 1 caller/destination inventory and KSM UID check

Run this before retirement and again in the final audit. It discovers expected pods from controllers and CNPG Cluster instances, not from the ambient label, and covers all Phase 1 callers plus the destination workloads formerly selected by the 10 transitional destination NPs (plus `immich-machine-learning` and `immich-valkey` for target-health coverage). It requires each expected Running pod to have the correct ServiceAccount, ambient label, redirection annotation, and no `allowedSourcePrefixes`; then requires every expected UID in both deduplicated KSM label and annotation sets on both Prometheus replicas.

```bash
: > /tmp/phase1-expected.tsv
cat > /tmp/phase1-workloads.tsv <<'EOF'
cnpg-system	deployment	cnpg-controller-manager
monitoring	statefulset	prometheus-ext
monitoring	statefulset	prometheus-prom-kp-prometheus
monitoring	statefulset	prom-grafana
monitoring	statefulset	alertmanager-prom-kp-alertmanager
monitoring	deployment	otel-agent-gateway
monitoring	deployment	otel-agent-trace-connector
monitoring	deployment	otel-collector-opentelemetry-collector
projectcontour	deployment	otel-collector
monitoring	daemonset	otel-logs-opentelemetry-collector-agent
immich	deployment	immich-server
immich	deployment	immich-machine-learning
immich	deployment	immich-valkey
thanos	deployment	caching-bucket-memcached
thanos	deployment	index-cache-memcached
thanos	deployment	thanos-query
thanos	deployment	thanos-receive-controller
thanos	deployment	thanos-receive-router
thanos	statefulset	thanos-compact
thanos	statefulset	thanos-receive-ingestor-default
thanos	statefulset	thanos-store
EOF
while IFS=$'\t' read -r ns kind name; do
  obj=$(kubectl -n "$ns" get "$kind" "$name" -o json)
  sel=$(jq -r '.spec.selector.matchLabels|to_entries|map("\(.key)=\(.value)")|join(",")' <<<"$obj")
  sa=$(jq -r '.spec.template.spec.serviceAccountName // "default"' <<<"$obj")
  if [ "$kind" = daemonset ]; then desired=$(jq -r '.status.desiredNumberScheduled' <<<"$obj"); else desired=$(jq -r '.spec.replicas' <<<"$obj"); fi
  pods=$(kubectl -n "$ns" get pods -l "$sel" -o json)
  count=$(jq '.items|length' <<<"$pods")
  [ "$count" -eq "$desired" ] || { echo "count mismatch $ns/$kind/$name: $count != $desired"; false; }
  jq -e --arg sa "$sa" '(.items|length)>0 and all(.items[]; .status.phase=="Running" and .spec.serviceAccountName==$sa and .metadata.labels["istio.io/dataplane-mode"]=="ambient" and .metadata.annotations["ambient.istio.io/redirection"]=="enabled" and ((.metadata.annotations["cni.projectcalico.org/allowedSourcePrefixes"]//"")|length)==0)' <<<"$pods" >/dev/null \
    || { echo "capture/identity check failed $ns/$kind/$name"; false; }
  jq -r --arg ns "$ns" '.items[] | [$ns,.metadata.name,.metadata.uid,.spec.serviceAccountName] | @tsv' <<<"$pods" >> /tmp/phase1-expected.tsv
done < /tmp/phase1-workloads.tsv
# CNPG destination pods are Cluster-owned, not Deployment/StatefulSet pods.
for spec in "default default cnpg-default" "immich immich immich"; do
  set -- $spec; ns=$1; cluster=$2; sa=$3
  instances=$(kubectl -n "$ns" get clusters.postgresql.cnpg.io "$cluster" -o jsonpath='{.spec.instances}')
  pods=$(kubectl -n "$ns" get pods -l "cnpg.io/cluster=$cluster" -o json)
  count=$(jq '.items|length' <<<"$pods")
  [ "$count" -eq "$instances" ] || { echo "CNPG count mismatch $ns/$cluster"; false; }
  jq -e --arg sa "$sa" '(.items|length)>0 and all(.items[]; .status.phase=="Running" and .spec.serviceAccountName==$sa and .metadata.labels["istio.io/dataplane-mode"]=="ambient" and .metadata.annotations["ambient.istio.io/redirection"]=="enabled" and ((.metadata.annotations["cni.projectcalico.org/allowedSourcePrefixes"]//"")|length)==0)' <<<"$pods" >/dev/null \
    || { echo "CNPG capture/identity check failed $ns/$cluster"; false; }
  jq -r --arg ns "$ns" '.items[] | [$ns,.metadata.name,.metadata.uid,.spec.serviceAccountName] | @tsv' <<<"$pods" >> /tmp/phase1-expected.tsv
done
cut -f1-3 /tmp/phase1-expected.tsv | sort -u > /tmp/phase1-expected-uids.tsv
for spec in "prometheus-prom-kp-prometheus-0 19090" "prometheus-prom-kp-prometheus-1 19091"; do
  set -- $spec; prompod=$1; port=$2
  kubectl -n monitoring port-forward "pod/$prompod" "$port:9090" >/tmp/prom-pf.log 2>&1 & PF=$!
  trap 'kill "$PF" 2>/dev/null || true; rm -f /tmp/prom-pf.log' EXIT
  sleep 1
  curl -fsSG "http://127.0.0.1:$port/api/v1/query" \
    --data-urlencode 'query=max by (namespace, pod, uid) (kube_pod_labels{label_istio_io_dataplane_mode="ambient"} == 1)' \
    | jq -r '.data.result[] | [.metric.namespace,.metric.pod,.metric.uid] | @tsv' | sort > "/tmp/ksm-labels-$prompod.tsv"
  curl -fsSG "http://127.0.0.1:$port/api/v1/query" \
    --data-urlencode 'query=max by (namespace, pod, uid) (kube_pod_annotations{annotation_ambient_istio_io_redirection="enabled"} == 1)' \
    | jq -r '.data.result[] | [.metric.namespace,.metric.pod,.metric.uid] | @tsv' | sort > "/tmp/ksm-annotations-$prompod.tsv"
  while IFS=$'\t' read -r ns podname uid; do
    row=$(printf '%s\t%s\t%s' "$ns" "$podname" "$uid")
    grep -qxF "$row" "/tmp/ksm-labels-$prompod.tsv" || { echo "missing KSM label UID $prompod $ns/$podname/$uid"; false; }
    grep -qxF "$row" "/tmp/ksm-annotations-$prompod.tsv" || { echo "missing KSM annotation UID $prompod $ns/$podname/$uid"; false; }
  done < /tmp/phase1-expected-uids.tsv
  curl -fsS "http://127.0.0.1:$port/api/v1/targets" \
    | jq -r '.data.activeTargets[] | [.labels.namespace,(.labels.pod//"-"),.health] | @tsv' > "/tmp/targets-$prompod.tsv"
  while IFS=$'\t' read -r ns podname uid sa; do
    case "$ns/$podname" in
      cnpg-system/cnpg-controller-manager-*|monitoring/prometheus-ext-*|immich/immich-machine-learning-*|immich/immich-valkey-*) continue;;
    esac
    rows=$(awk -F'\t' -v ns="$ns" -v pod="$podname" '$1==ns && $2==pod {print $3}' "/tmp/targets-$prompod.tsv")
    [ -n "$rows" ] || { echo "missing dashboard target $prompod $ns/$podname"; false; }
    if printf '%s\n' "$rows" | grep -qv '^up$'; then echo "down target $prompod $ns/$podname"; false; fi
  done < /tmp/phase1-expected.tsv
  kill "$PF" 2>/dev/null || true; wait "$PF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/prom-pf.log
done
```

The same loop asserts target health from the independent expected inventory before retirement and in the final audit: every expected pod except the intentionally-unscraped CNPG operator `8080`, `prometheus-ext` pods (not scraped by kp), `immich-machine-learning`, and `immich-valkey` must have at least one up target, and no expected pod may have a down target. Also run the runbook's full live ambient label/annotation UID diff to cover remaining Phase 0 workloads.

---

### Task 1: Pre-stage CNPG operator authorization policies

**Files:**
- Modify: `istio-authorizationpolicy-cnpg-default.yaml`
- Modify: `immich/istio-authorizationpolicies.yaml`
- Create: `istio-authorizationpolicy-cnpg-operator.yaml`
- Modify: `cluster.default.yaml` (`NetworkPolicy/cnpg-default` add outer `15008` rule)
- Modify: `immich/networkpolicies.yaml` (`NetworkPolicy/immich-postgres` add outer `15008` rule)

**Interfaces:**
- Consumes: live `AuthorizationPolicy/cnpg-default-allow` and `AuthorizationPolicy/immich-postgres-allow` with combined `ipBlock 192.168.224.0/20 -> ["8000","9187"]`; nine CNPG webhooks (`failurePolicy: Fail`) targeting `cnpg-webhook-service:443` → pod `9443`; operator Deployment currently unmeshed with SA `cnpg-manager`; existing `default/cnpg-default` and `immich/immich-postgres` NetworkPolicies.
- Produces: split `ipBlock` rules for `8000` and `9187`; principal `cluster.local/ns/cnpg-system/sa/cnpg-manager` → `8000` on both APs; new `cnpg-system/cnpg-operator-allow` with `all -> 9443` only; outer-only `15008` rules from the operator selector on both CNPG destination NPs. All are inert until Task 2 captures the operator. The root Application `vmubtkube-a` applies this root-level AP file into `cnpg-system` (cross-namespace manifest, like the projectcontour AP files); it is not part of the `cnpg` Application.

- [x] **Step 1: Branch from latest origin/main and verify preconditions.**

```bash
git fetch origin
git worktree add .worktrees/istio-cnpg-operator-policy -b feat/istio-cnpg-operator-policy origin/main
cd .worktrees/istio-cnpg-operator-policy
test -f docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers-design.md
test -f docs/superpowers/plans/2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers.md
kubectl config current-context
kubectl -n default get authorizationpolicy cnpg-default-allow -o yaml
kubectl -n immich get authorizationpolicy immich-postgres-allow -o yaml
kubectl -n cnpg-system get deploy,pod -o wide
kubectl get clusters.postgresql.cnpg.io -A -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,READY:.status.readyInstances,PHASE:.status.phase'
```

Expected: branch is `feat/istio-cnpg-operator-policy`; both APs still show the combined `ipBlock` rule and no operator principal; `cnpg-controller-manager` is unmeshed with SA `cnpg-manager`; all four CNPG Clusters are healthy. If live differs, stop and report.

- [x] **Step 2: Split the combined rules and add the operator principal.**

In `istio-authorizationpolicy-cnpg-default.yaml` and the `immich-postgres-allow` document in `immich/istio-authorizationpolicies.yaml`, replace the single rule with `ipBlocks: [192.168.224.0/20]` and `ports: ["8000", "9187"]` with two independent `ipBlock` rules — one `ports: ["8000"]` and one `ports: ["9187"]` — and add:

```yaml
  - from:
    - source:
        principals:
        - cluster.local/ns/cnpg-system/sa/cnpg-manager
    to:
    - operation:
        ports: ["8000"]
```

Update the header comments in both files to state the operator principal covers status `8000` and that the `9187` IP allowance remains until Prometheus is enrolled.

- [x] **Step 3: Add outer-only 15008 NetworkPolicy rules.**

In `cluster.default.yaml` (`NetworkPolicy/cnpg-default`) and `immich/networkpolicies.yaml` (`NetworkPolicy/immich-postgres`), add before the existing inner `8000` operator rule:

```yaml
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: cnpg-system
          podSelector:
            matchLabels:
              app.kubernetes.io/name: cloudnative-pg
      ports:
        - protocol: TCP
          port: 15008
```

Keep all existing rules (including inner `8000` and link-local `8000`) unchanged; do not pair inner port with `15008`. These rules are inert while the operator is unmeshed and move with the pre-stage policy change so the capture PR does not touch `immich/` or root Application files.

- [x] **Step 4: Add the operator webhook ALLOW policy.**

Create `istio-authorizationpolicy-cnpg-operator.yaml`:

```yaml
# ALLOW policy for the CNPG operator. The kube-apiserver calls the CNPG
# admission webhooks (failurePolicy: Fail) through cnpg-webhook-service:443 ->
# pod 9443; admission webhook traffic is the design rule 3 open exception and cannot
# be identified as a mesh caller. Port 8080 metrics is intentionally not
# opened (no monitor scrapes it today). Inert until the operator is captured.
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: cnpg-operator-allow
  namespace: cnpg-system
spec:
  selector:
    matchLabels:
      app.kubernetes.io/name: cloudnative-pg
  action: ALLOW
  rules:
  - to:
    - operation:
        ports: ["9443"]
```

- [x] **Step 5: Assert, validate, commit, and open the PR.**

```bash
yq 'select(.kind=="AuthorizationPolicy" and .metadata.name=="cnpg-default-allow") |
  .spec.rules[] | [((.from[]?.source.principals // [])|join(",")), ((.from[]?.source.ipBlocks // [])|join(",")), ((.to[]?.operation.ports // [])|join(","))] | @tsv' istio-authorizationpolicy-cnpg-default.yaml
yq 'select(.kind=="AuthorizationPolicy" and .metadata.name=="immich-postgres-allow") |
  .spec.rules[] | [((.from[]?.source.principals // [])|join(",")), ((.from[]?.source.ipBlocks // [])|join(",")), ((.to[]?.operation.ports // [])|join(","))] | @tsv' immich/istio-authorizationpolicies.yaml
yq -e '.spec.rules | length == 1' istio-authorizationpolicy-cnpg-operator.yaml
yq -e '((.spec.rules[0].to[0].operation.ports | length) == 1) and ((.spec.rules[0].to[0].operation.ports | join(",")) == "9443") and (.spec.rules[0].from == null)' istio-authorizationpolicy-cnpg-operator.yaml
while read -r f name; do
  yq -e "select(.kind==\"NetworkPolicy\" and .metadata.name==\"$name\") | ([.spec.ingress[] | select([.ports[]?.port] | any_c(. == 15008)) | .from[] | select(.namespaceSelector.matchLabels[\"kubernetes.io/metadata.name\"] == \"cnpg-system\" and .podSelector.matchLabels[\"app.kubernetes.io/name\"] == \"cloudnative-pg\")] | length == 1)" "$f" >/dev/null || { echo "15008 CNPG operator source selector mismatch $f/$name"; false; }
done <<'EOF'
cluster.default.yaml cnpg-default
immich/networkpolicies.yaml immich-postgres
EOF
git add istio-authorizationpolicy-cnpg-default.yaml immich/istio-authorizationpolicies.yaml istio-authorizationpolicy-cnpg-operator.yaml cluster.default.yaml immich/networkpolicies.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "feat(istio): pre-stage CNPG operator authorization policies"
git push -u origin feat/istio-cnpg-operator-policy
gh pr create --base main --head feat/istio-cnpg-operator-policy \
  --title "feat(istio): pre-stage CNPG operator authorization policies" \
  --body "Splits the combined CNPG default/immich PodCIDR rule by port, adds the cnpg-manager principal on 8000, adds the cnpg-system operator ALLOW policy for the kube-apiserver webhook port 9443, and pre-stages outer-only 15008 rules from the operator on default/immich CNPG NetworkPolicies. No workload is captured yet; IP fallbacks and inner NP rules stay live. Spec: docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers-design.md"
```

Expected: both APs show separate `8000`/`9187` `ipBlock` rules plus the `cnpg-manager` principal with ports in `.to[].operation.ports`; both NetworkPolicies include port `15008`; `cnpg-operator-allow` has exactly one rule with port `9443` and no `from`; validators pass; PR opened. Wait for merge, ArgoCD root/immich sync, and live verification that `cnpg-default-allow`, `immich-postgres-allow`, and `cnpg-operator-allow` exist and report `ZtunnelAccepted=True`, and both NPs show `15008`; operator and Prometheus traffic is unchanged.

- [x] **Step 6: Rollback.**

Revert the PR; all three policy changes and both inert `15008` NP rules return to prior state while the operator is uncaptured and the old combined `ipBlock` rules return. Verify CNPG status and Prometheus targets are unchanged.

**Completion gate:** PR merged; three APs live and accepted; both destination NPs have `15008`; no capture or namespace label yet.

---

### Task 2: Capture the CNPG operator

**Files:**
- Create: `vendored/cnpg/kustomization.yaml`
- Modify: `application.vendored-cnpg.yaml` (source path `vendored/cnpg/base` → `vendored/cnpg`)
- Modify: `vendir.yml` (add a comment next to the CNPG entry noting the overlay names `base/cnpg-1.31.0.yaml` and must be updated when Renovate/vendir bumps the version)

**Interfaces:**
- Consumes: live CNPG operator Deployment `cnpg-controller-manager` in `cnpg-system`, labels `app.kubernetes.io/name: cloudnative-pg`, SA `cnpg-manager`; Task 1 policies and pre-staged `15008` rules; `vendir.yml` prohibition on hand-editing `vendored/*/base`; `vendored/contour` kustomize-overlay pattern.
- Produces: operator pod ambient with existing SA/automount; `cnpg-system/cnpg-operator-allow` active; Task 1's outer-only `15008` rules on `default/cnpg-default` and `immich/immich-postgres` become active; existing inner `8000` NP rules and both `ipBlock` rules remain until Task 16.

- [x] **Step 1: Branch and record baseline.**

```bash
git fetch origin
git worktree add .worktrees/istio-cnpg-operator-capture -b feat/istio-cnpg-operator-capture origin/main
cd .worktrees/istio-cnpg-operator-capture
kubectl config current-context
kubectl -n cnpg-system get pod -l app.kubernetes.io/name=cloudnative-pg -o json \
  | jq -r '.items[] | [.metadata.name,.metadata.uid,.spec.serviceAccountName,(.spec.automountServiceAccountToken|tostring),(.metadata.annotations["ambient.istio.io/redirection"]//"missing")] | @tsv'
kubectl -n argocd get application cnpg -o jsonpath='{.status.sync.status}{"\t"}{.status.health.status}{"\n"}'
kubectl -n default get authorizationpolicy cnpg-default-allow -o yaml
kubectl -n immich get authorizationpolicy immich-postgres-allow -o yaml
```

Expected: operator unmeshed, SA `cnpg-manager`, automount unset/true; `cnpg` Application Synced/Healthy; Task 1 policies and both destination `15008` NP rules live. Stop if not.

- [x] **Step 2: Add the kustomize overlay and switch the Application path.**

Create `vendored/cnpg/kustomization.yaml`:

```yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - base/cnpg-1.31.0.yaml
patches:
  - target:
      kind: Deployment
      name: cnpg-controller-manager
      namespace: cnpg-system
    patch: |-
      - op: add
        path: /spec/template/metadata/labels/istio.io~1dataplane-mode
        value: ambient
```

In `application.vendored-cnpg.yaml`, change `spec.source.path` from `vendored/cnpg/base` to `vendored/cnpg`. Do not edit anything under `vendored/cnpg/base`. In `vendir.yml` add a comment next to the CNPG entry noting that `vendored/cnpg/kustomization.yaml` names `base/cnpg-1.31.0.yaml` directly and must be updated if a future Renovate/vendir bump changes the versioned asset filename.

- [x] **Step 3: Assert, validate, commit, and open the PR.**

```bash
kubectl kustomize vendored/cnpg \
  | yq 'select(.kind=="Deployment" and .metadata.name=="cnpg-controller-manager") | .spec.template.metadata.labels["istio.io/dataplane-mode"]'
yq 'select(.kind=="NetworkPolicy" and .metadata.name=="cnpg-default") | .spec.ingress[].ports[]?.port' cluster.default.yaml
yq 'select(.kind=="NetworkPolicy" and .metadata.name=="immich-postgres") | .spec.ingress[].ports[]?.port' immich/networkpolicies.yaml
git add vendored/cnpg/kustomization.yaml application.vendored-cnpg.yaml vendir.yml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "feat(istio): capture the CNPG operator in ambient mode"
git push -u origin feat/istio-cnpg-operator-capture
gh pr create --base main --head feat/istio-cnpg-operator-capture \
  --title "feat(istio): capture the CNPG operator in ambient mode" \
  --body "Adds a kustomize overlay for the vendored CNPG release with an ambient pod label on cnpg-controller-manager, switches the cnpg Application path to the overlay, and notes the versioned overlay asset in vendir.yml. Task 1 already pre-staged the operator ALLOW policy and outer-only 15008 NetworkPolicy rules on default/immich CNPG. Existing IP fallbacks and inner rules stay live for rollback. Spec: docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers-design.md"
```

Expected: `kustomize build` emits the operator Deployment with `istio.io/dataplane-mode: ambient`; both NetworkPolicies include port `15008`; validators pass. Wait for merge and ArgoCD `cnpg` Synced/Healthy (path change applies same resources with the label).

- [x] **Step 4: Post-merge live verification.**

```bash
kubectl -n argocd get application cnpg -o jsonpath='{.status.sync.status}{"\t"}{.status.health.status}{"\n"}'
kubectl -n cnpg-system rollout status deploy/cnpg-controller-manager --timeout=5m
kubectl -n cnpg-system get pods -l app.kubernetes.io/name=cloudnative-pg -o json \
  | jq -r '.items[] | [.metadata.name,.metadata.uid,.spec.serviceAccountName,(.spec.automountServiceAccountToken|tostring),.metadata.labels["istio.io/dataplane-mode"],(.metadata.annotations["ambient.istio.io/redirection"]//"missing"),(.metadata.annotations["cni.projectcalico.org/allowedSourcePrefixes"]//"none")] | @tsv'
# Filtered ztunnel dump: cnpg-system operator must be HBONE with SA cnpg-manager
ZT=$(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
kubectl -n istio-system port-forward "pod/$ZT" 15000:15000 >/tmp/ztunnel-pf.log 2>&1 & ZTPF=$!
trap 'kill "$ZTPF" 2>/dev/null || true; rm -f /tmp/ztunnel-pf.log' EXIT
sleep 2
curl -fsS http://127.0.0.1:15000/config_dump | jq -r '.workloads[] | select(.namespace=="cnpg-system") | [.name,.serviceAccount,.protocol] | @tsv'
kill "$ZTPF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/ztunnel-pf.log
# CNPG health, webhook dry-run (no persistence), operator log, Prometheus targets
kubectl get clusters.postgresql.cnpg.io -A -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,READY:.status.readyInstances,PHASE:.status.phase'
kubectl -n default annotate clusters.postgresql.cnpg.io/default istio-capture-probe=true --dry-run=server -o name
kubectl -n cnpg-system logs deploy/cnpg-controller-manager --since=10m | grep -E 'Cannot extract Pod status|statusCollectionError|error' || true
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=10m --tail=2000 \
  | grep -E 'sa/cnpg-manager' | grep -E '8000|allow policies exist, but none allowed' | tail -50
kubectl -n monitoring port-forward pod/prometheus-prom-kp-prometheus-0 19090:9090 >/tmp/prom-pf.log 2>&1 & PF=$!
trap 'kill "$PF" 2>/dev/null || true; rm -f /tmp/prom-pf.log' EXIT
sleep 1
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=up{namespace=~"default|immich|weknora|woodpecker",container="postgres"}' | jq -r '.data.result[] | [.metric.namespace,.metric.pod,.value[1]] | @tsv'
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=ALERTS{alertname="IstioPodNotCaptured"}' | jq '.data.result | length'
kill "$PF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/prom-pf.log
```

Expected: operator pod has ambient label, `redirection=enabled`, no `allowedSourcePrefixes`, SA `cnpg-manager`, automount true; ztunnel lists it as `HBONE`; all four CNPG clusters healthy/ready (allow a few reconcilers after rollout); dry-run annotation succeeds (webhook admission reachable); operator logs show no persistent `Cannot extract Pod status` or status-collection errors; ztunnel logs show `cnpg-manager` allowed to default/immich `8000` over HBONE (and unmeshed `weknora`/`woodpecker` still reconcile via passthrough); all 7 CNPG Postgres metrics targets `up == 1`; `IstioPodNotCaptured` result count 0. Run the ztunnel capacity check recipe and record results (operator alone should add negligible load). If any check fails, stop before the next task; if ztunnel on the operator node fails, all nine `failurePolicy: Fail` CNPG webhooks fail and block CNPG CR writes including ScheduledBackup creation, so roll back the capture promptly.

- [x] **Step 5: Rollback.**

Revert the PR (removes the overlay ambient label; `application.vendored-cnpg.yaml` returns to base path) and wait for the operator Deployment rollout to complete unmeshed. Task 1's pre-staged `15008` NP rules and policies remain live and inert; the split `ipBlock 8000` rule from Task 1 still admits the operator. Verify CNPG health, webhook dry-run, and status collection resume plaintext. Do not remove Task 1 policies while the operator is unmeshed/captured; keep the SA and token.

**Completion gate:** PR merged; CNPG operator ambient with SA `cnpg-manager` and automount on; HBONE status verified; webhook and all four clusters healthy; Prometheus CNPG targets up; ztunnel capacity check recorded; capture alert quiet; rollback instructions recorded.

---

### Task 3: Pre-stage `prometheus-ext` identity and policies

**Files:**
- Modify: `prometheus-ext.yaml` (set `spec.automountServiceAccountToken: false` on `Prometheus/ext`)
- Create: `istio-authorizationpolicy-prometheus.yaml` (initial document: `prometheus-ext-allow`)
- Modify: `thanos/istio-authorizationpolicies.yaml` (split router `ipBlock` by port; add `prometheus-ext` principal on `19291`)
- Modify: `thanos/networkpolicies.yaml` (`NetworkPolicy/thanos-receive-router` add outer `15008` from monitoring Prometheus pods)

**Interfaces:**
- Consumes: `Prometheus/ext` CR with existing SA `prometheus-ext`; router `AuthorizationPolicy/thanos-receive-router-allow` combined `ipBlock -> ["19291","10902"]`; router NP currently allows ipBlock 19291 and monitoring Prometheus 10902; `prometheus-ext` target list (15 targets; only router is meshed).
- Produces: ext pods roll unmeshed with automount off; new `monitoring/prometheus-ext-allow` open `9090` rule; split router AP rules (`ipBlock 19291`, `ipBlock 10902`, principal `prometheus-ext -> 19291`); router NP outer `15008` from monitoring Prometheus pods (pre-staged, inert until capture, covers both ext and future kp). No ambient label yet.

- [x] **Step 1: Branch and verify preconditions.**

```bash
git fetch origin
git worktree add .worktrees/istio-prom-ext-policy -b feat/istio-prom-ext-policy origin/main
cd .worktrees/istio-prom-ext-policy
kubectl config current-context
kubectl -n monitoring get prometheus ext -o jsonpath='{.spec.serviceAccountName}{"\t"}{.spec.automountServiceAccountToken}{"\n"}'
kubectl -n monitoring get pods -l app.kubernetes.io/name=prometheus -o wide --show-labels
test -n "$(kubectl -n monitoring get pods -l app.kubernetes.io/name=prometheus,app.kubernetes.io/instance=ext -o name)" || { echo "ext AP selector labels missing on live pods"; false; }
kubectl -n thanos get authorizationpolicy thanos-receive-router-allow -o yaml
```

Expected: `Prometheus/ext` exists with SA `prometheus-ext`; both ext pods emulate live 2-replica set unmeshed and carry the AP selector labels `app.kubernetes.io/name=prometheus,app.kubernetes.io/instance=ext`; router AP has combined ipBlock rule. Stop if Task 2 not merged/verified.

- [x] **Step 2: Set automount off and stage the ext ALLOW policy.**

In `prometheus-ext.yaml` under the `Prometheus/ext` `spec:` add:

```yaml
  # No Kubernetes SD or API calls; static scrape/alertmanager/remote-write configs only.
  # The ServiceAccount object stays (and its RBAC is optional cleanup).
  automountServiceAccountToken: false
```

Create `istio-authorizationpolicy-prometheus.yaml` with the first document:

```yaml
# Prometheus ALLOW policies in monitoring. Both Prometheus Services publish
# plain-HTTP design rule 2 LAN endpoints on 9090 (legacy exception); reloader 8080
# stays principal-only for self-scrape. Policies are inert until captured.
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: prometheus-ext-allow
  namespace: monitoring
spec:
  selector:
    matchLabels:
      app.kubernetes.io/name: prometheus
      app.kubernetes.io/instance: ext
  action: ALLOW
  rules:
  - to:
    - operation:
        ports: ["9090"]
```

- [x] **Step 3: Split the router AP, add the ext principal, and pre-stage router NP 15008.**

In `thanos/istio-authorizationpolicies.yaml`, replace `thanos-receive-router-allow`'s single `ipBlocks` rule (`ports: ["19291","10902"]`) with:

```yaml
    - from:
        - source:
            ipBlocks:
              - 192.168.224.0/20
      to:
        - operation:
            ports:
              - "19291"
    - from:
        - source:
            ipBlocks:
              - 192.168.224.0/20
      to:
        - operation:
            ports:
              - "10902"
    - from:
        - source:
            principals:
              - cluster.local/ns/monitoring/sa/prometheus-ext
      to:
        - operation:
            ports:
              - "19291"
```

Keep both `ipBlock` rules (rollback fallback). Update the file header comment to note the split and pending Prometheus/connector principals.

In `thanos/networkpolicies.yaml` under `NetworkPolicy/thanos-receive-router` add (keeping existing 19291/10902/link-local rules):

```yaml
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: monitoring
          podSelector:
            matchLabels:
              app.kubernetes.io/name: prometheus
      ports:
        - protocol: TCP
          port: 15008
```

This rule is inert while both Prometheus instances are unmeshed and pre-stages the router outer port before `prometheus-ext` capture (the pod selector covers both ext and future kp).

- [x] **Step 4: Assert, validate, commit, and open the PR.**

```bash
yq -e 'select(.kind=="Prometheus" and .metadata.name=="ext") | .spec.automountServiceAccountToken == false' prometheus-ext.yaml
yq -e '.spec.rules[]?.to[]?.operation.ports' istio-authorizationpolicy-prometheus.yaml
yq 'select(.kind=="AuthorizationPolicy" and .metadata.name=="thanos-receive-router-allow") |
  .spec.rules[] | [(.from[]?.source.ipBlocks // [] | join(",")), (.from[]?.source.principals // [] | join(",")), (.to[]?.operation.ports // [] | join(","))] | @tsv' thanos/istio-authorizationpolicies.yaml
yq -e 'select(.kind=="NetworkPolicy" and .metadata.name=="thanos-receive-router") | ([.spec.ingress[] | select([.ports[]?.port] | any_c(. == 15008))] | length == 1) and ([.spec.ingress[] | select([.ports[]?.port] | any_c(. == 15008)) | .from[] | select(.namespaceSelector.matchLabels["kubernetes.io/metadata.name"] == "monitoring" and .podSelector.matchLabels["app.kubernetes.io/name"] == "prometheus")] | length == 1)' thanos/networkpolicies.yaml >/dev/null || { echo "router 15008 source selector mismatch"; false; }
git add prometheus-ext.yaml istio-authorizationpolicy-prometheus.yaml thanos/istio-authorizationpolicies.yaml thanos/networkpolicies.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "feat(istio): pre-stage prometheus-ext identity and policies"
git push -u origin feat/istio-prom-ext-policy
gh pr create --base main --head feat/istio-prom-ext-policy \
  --title "feat(istio): pre-stage prometheus-ext identity and policies" \
  --body "Disables prometheus-ext token automount (no Kubernetes SD), pre-stages the design rule 2 open 9090 AuthorizationPolicy, splits the Thanos router AP by port with the prometheus-ext principal on 19291, and pre-stages the router NetworkPolicy outer 15008 rule from monitoring Prometheus pods. No capture yet; IP fallbacks remain. Spec: docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers-design.md"
```

Expected: assertions show `false` for ext automount, open `9090`, separated `ipBlock` rules and ext principal, and router NP `15008` has the monitoring Prometheus source selector. Wait for merge and ArgoCD sync (`vmubtkube-a`, `thanos`); verify both ext pods rolled **unmeshed** with `automountServiceAccountToken: false` live, 15/15 targets up, remote-write tenant `ext` fresh, APs accepted, router NP has `15008`, operator/other traffic unchanged.

- [x] **Step 5: Rollback.**

Revert the PR (restores automount true and the combined router AP rule, removes the ext AP and router `15008` rule); pods roll back unmeshed. Verify 15 targets/tenant freshness after rollout.

**Completion gate:** PR merged; ext pods unmeshed with automount false; policies live/accepted/inert; router AP split and NP `15008` pre-stage assertions pass.

---

### Task 4: Capture `prometheus-ext`

**Files:**
- Modify: `prometheus-ext.yaml` (add `podMetadata.labels["istio.io/dataplane-mode"]: ambient` to `Prometheus/ext` spec)

**Interfaces:**
- Consumes: Task 3 policies/automount and router NP outer `15008` rule (already pre-staged and inert); router AP principal `prometheus-ext -> 19291`; router NP keeps `ipBlock 19291` and monitoring Prometheus `10902` inner rule.
- Produces: both ext pods ambient/HBONE; no NetworkPolicy file changes (router NP already admits monitoring Prometheus pods on outer `15008` from Task 3).

- [x] **Step 1: Branch and verify preconditions.**

```bash
git fetch origin
git worktree add .worktrees/istio-prom-ext-capture -b feat/istio-prom-ext-capture origin/main
cd .worktrees/istio-prom-ext-capture
kubectl config current-context
kubectl -n monitoring get pods -l app.kubernetes.io/name=prometheus -o json \
  | jq -r '.items[] | [.metadata.name,.spec.serviceAccountName,(.spec.automountServiceAccountToken|tostring),(.metadata.labels["istio.io/dataplane-mode"]//"-")] | @tsv'
kubectl -n thanos get networkpolicy thanos-receive-router -o yaml
```

Expected: ext pods unmeshed with SA `prometheus-ext`, automount false; router NP has the Task 3 `15008` rule. If not, stop.

- [x] **Step 2: Add the capture label.**

In `prometheus-ext.yaml` under `Prometheus/ext.spec` add:

```yaml
  podMetadata:
    labels:
      istio.io/dataplane-mode: ambient
```

Do not change `thanos/networkpolicies.yaml`; the router `15008` rule was pre-staged in Task 3.

- [x] **Step 3: Assert, validate, commit, and open the PR.**

```bash
yq 'select(.kind=="Prometheus" and .metadata.name=="ext") | .spec.podMetadata.labels["istio.io/dataplane-mode"]' prometheus-ext.yaml
git add prometheus-ext.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "feat(istio): capture prometheus-ext in ambient mode"
git push -u origin feat/istio-prom-ext-capture
gh pr create --base main --head feat/istio-prom-ext-capture \
  --title "feat(istio): capture prometheus-ext in ambient mode" \
  --body "Adds the ambient podMetadata label to Prometheus/ext. The pre-staged router NetworkPolicy 15008 rule from Task 3 covers HBONE; existing ipBlock/inner rules stay for rollback. Spec: docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers-design.md"
```

Expected: validators pass; wait for ArgoCD `vmubtkube-a` sync (capture PR changes only `prometheus-ext.yaml`) and ext StatefulSet rolling update.

- [x] **Step 4: Post-merge live verification.**

```bash
kubectl -n monitoring rollout status statefulset/prometheus-ext --timeout=10m
kubectl -n monitoring get pods -l app.kubernetes.io/name=prometheus,prometheus=ext -o json \
  | jq -r '.items[] | [.metadata.name,.spec.serviceAccountName,(.spec.automountServiceAccountToken|tostring),.metadata.labels["istio.io/dataplane-mode"],(.metadata.annotations["ambient.istio.io/redirection"]//"missing")] | @tsv'
# Filtered ztunnel dump: both ext pods HBONE SA prometheus-ext
# Per-pod target/remote-write checks (port-forward each replica)
for pod in prometheus-ext-0 prometheus-ext-1; do
  kubectl -n monitoring port-forward "pod/$pod" 19092:9090 >/tmp/prom-pf.log 2>&1 & PF=$!
  trap 'kill "$PF" 2>/dev/null || true; rm -f /tmp/prom-pf.log' EXIT
  sleep 1
  curl -fsSG http://127.0.0.1:19092/api/v1/query --data-urlencode 'query=count(up == 1)' | jq -e --arg p "$pod" '{pod:$p, n:(.data.result[0].value[1]//"0")}'
  curl -fsSG "http://127.0.0.1:19092/api/v1/query" --data-urlencode 'query=increase(prometheus_remote_storage_samples_failed_total[5m])' | jq -e '(.status=="success") and (.data.result|length)>0 and all(.data.result[]; (.value[1]|tonumber)==0)' >/dev/null
  curl -fsSG "http://127.0.0.1:19092/api/v1/query" --data-urlencode 'query=increase(prometheus_remote_storage_samples_retried_total[5m])' | jq -e '(.status=="success") and (.data.result|length)>0 and all(.data.result[]; (.value[1]|tonumber)==0)' >/dev/null
  curl -fsSG "http://127.0.0.1:19092/api/v1/query" --data-urlencode 'query=time() - prometheus_remote_storage_queue_highest_sent_timestamp_seconds' | jq -e '(.status=="success") and (.data.result|length)>0 and all(.data.result[]; (.value[1]|tonumber)<120)' >/dev/null
  curl -fsSG "http://127.0.0.1:19092/api/v1/query" --data-urlencode 'query=prometheus_remote_storage_samples_pending' | jq -e '(.status=="success") and (.data.result|length)>0' >/dev/null
  curl -fsS http://127.0.0.1:19092/api/v1/alertmanagers | jq -c '[.data.activeAlertmanagers[].url]'
  kill "$PF" 2>/dev/null || true; wait "$PF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/prom-pf.log
done
# Direct LAN endpoint (not port-forward) must answer read-only readiness.
curl -fsS --max-time 8 http://prometheus-ext.k8s.somemissing.info:9090/-/ready | grep -qx 'Prometheus Server is Ready.'
kubectl -n thanos port-forward svc/thanos-query 19095:9090 >/tmp/tq-pf.log 2>&1 & TQ=$!
trap 'kill "$TQ" 2>/dev/null || true; rm -f /tmp/tq-pf.log' EXIT
sleep 1
for c in vmubtkube-a ext docker01; do
  curl -fsSG http://127.0.0.1:19095/api/v1/query --data-urlencode "query=count(up{cluster=\"$c\"})" | jq -c --arg c "$c" '{tenant:$c,status,n:(.data.result[0].value[1]//"0"),warnings:(.warnings//[])}'
  curl -fsSG http://127.0.0.1:19095/api/v1/query --data-urlencode "query=time() - max(timestamp(up{cluster=\"$c\"}))" | jq -c --arg c "$c" '{tenant:$c,age:(.data.result[0].value[1]//"missing")}'
done
# Per-writer Thanos freshness with dedup disabled (both ext replicas must be present and fresh).
curl -fsSG http://127.0.0.1:19095/api/v1/query \
  --data-urlencode 'query=time() - max by (prometheus_replica) (timestamp(up{cluster="ext"}))' \
  --data-urlencode 'dedup=false' \
  | jq -e '(.status=="success") and ((.warnings//[])|length)==0 and (([.data.result[].metric.prometheus_replica]|sort)==(["prometheus-ext-0","prometheus-ext-1"]|sort)) and all(.data.result[]; (.value[1]|tonumber)<600)' >/dev/null
kill "$TQ" 2>/dev/null || true; trap - EXIT; rm -f /tmp/tq-pf.log
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=10m --tail=2000 \
  | grep -E 'src[.]identity="spiffe://cluster[.]local/ns/monitoring/sa/prometheus-ext"' \
  | grep -E '19291|allow policies exist, but none allowed' | tail -50
```

Expected: both ext pods ambient, `redirection=enabled`, SA `prometheus-ext`, automount false; ztunnel HBONE; each replica target count matches the live baseline and independently expected inventory (plan-time baseline 15), nonempty remote-write series, zero 5m failed/retried increase, fresh highest-sent timestamp; active Alertmanager URL present; tenant `ext` has 15 series and freshness <600s with no warnings, and Thanos with `dedup=false` shows both ext writers fresh; direct LAN `prometheus-ext.k8s.somemissing.info:9090/-/ready` answers ready; no production ztunnel denies; `IstioPodNotCaptured` quiet (5m window); other tenants unchanged. Mark idle flows as idle rather than verified. Run the ztunnel capacity check recipe and record results (stop if CPU >0.4 cores, memory >400Mi, or sustained throttling).

- [x] **Step 5: Rollback.**

Revert the capture PR: ext pods roll unmeshed; the router `ipBlock 19291`, router NP 19291 inner rule, and pre-staged router `15008` rule remain (Task 3 retained), so ext's plaintext remote write continues. Verify 15/15 targets, tenant freshness, and router logs after rollout. Keep Task 3 policies until ext is unmeshed.

**Completion gate:** PR merged; ext both replicas captured; target/remote-write/freshness and ztunnel identity checks pass; ztunnel capacity recorded; capture alert quiet.

---

### Task 5: Pre-stage `prometheus-prom-kp-prometheus` policies

**Files:**
- Modify: `istio-authorizationpolicy-prometheus.yaml` (add `prometheus-prom-kp-prometheus-allow` document)
- Modify: `istio-authorizationpolicy-cnpg-default.yaml` (add `prom-kp-prometheus -> 9187`)
- Modify: `immich/istio-authorizationpolicies.yaml` (add `prom-kp-prometheus -> 9187`, `8081`, `8082`)
- Modify: `thanos/istio-authorizationpolicies.yaml` (add `prom-kp-prometheus` principals to query/router/store/compact/controller/ingestor/both memcached)
- Modify: `cluster.default.yaml` (`NetworkPolicy/cnpg-default` add outer `15008` from monitoring Prometheus pods)
- Modify: `immich/networkpolicies.yaml` (`NetworkPolicy/immich-server` and `NetworkPolicy/immich-postgres` add outer `15008` from monitoring Prometheus pods)
- Modify: `thanos/networkpolicies.yaml` (`NetworkPolicy/thanos-store`, `thanos-compact`, `thanos-receive-controller`, `thanos-receive-ingestor-default`, `thanos-caching-bucket-memcached`, `thanos-index-cache-memcached` add outer `15008` from monitoring Prometheus pods; router already has it from Task 3)

**Interfaces:**
- Consumes: Task 1 split CNPG rules; Task 3 split router AP and router NP `15008`; live `prometheus-prom-kp-prometheus` SA `prom-kp-prometheus`; existing destination APs and the nine remaining destination NPs.
- Produces: `monitoring/prometheus-prom-kp-prometheus-allow` (`open 9090` + self principal `8080`); principal `cluster.local/ns/monitoring/sa/prom-kp-prometheus` added on every Phase 1 meshed destination port (see mapping below); outer-only `15008` rules from monitoring Prometheus pods on the nine remaining destination NPs (router already Task 3). Existing `ipBlock` rules and inner NP rules remain.

- [x] **Step 1: Branch and verify preconditions.**

```bash
git fetch origin
git worktree add .worktrees/istio-prom-kp-policy -b feat/istio-prom-kp-policy origin/main
cd .worktrees/istio-prom-kp-policy
kubectl config current-context
kubectl -n monitoring get pods -l app.kubernetes.io/name=prometheus -o json \
  | jq -r '.items[] | [.metadata.name,.spec.serviceAccountName,(.metadata.labels["istio.io/dataplane-mode"]//"-")] | @tsv'
test -n "$(kubectl -n monitoring get pods -l app.kubernetes.io/name=prometheus,app.kubernetes.io/instance=prom-kp-prometheus -o name)" || { echo "kp AP selector labels missing on live pods"; false; }
kubectl -n monitoring get prometheus prom-kp-prometheus -o jsonpath='{.spec.serviceAccountName}{"\n"}'
kubectl get authorizationpolicy -A -o json | jq -r '.items[] | select(.metadata.namespace=="default" or .metadata.namespace=="immich" or .metadata.namespace=="thanos") | [.metadata.namespace,.metadata.name] | @tsv' | sort
```

Expected: ext pods captured (Task 4 verified), kp pods unmeshed with SA `prom-kp-prometheus` and live AP selector labels `app.kubernetes.io/name=prometheus,app.kubernetes.io/instance=prom-kp-prometheus`; all destination APs present. Stop if preconditions fail.

- [x] **Step 2: Add the kp Prometheus ALLOW policy.**

Append a second document to `istio-authorizationpolicy-prometheus.yaml`:

```yaml
---
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: prometheus-prom-kp-prometheus-allow
  namespace: monitoring
spec:
  selector:
    matchLabels:
      app.kubernetes.io/name: prometheus
      app.kubernetes.io/instance: prom-kp-prometheus
  action: ALLOW
  rules:
  - to:
    - operation:
        ports: ["9090"]
  - from:
    - source:
        principals:
        - cluster.local/ns/monitoring/sa/prom-kp-prometheus
    to:
    - operation:
        ports: ["8080"]
```

- [x] **Step 3: Add destination principals without removing any `ipBlock`.**

Apply these rule additions (keep existing rules and selectors):

| File / policy | Add principal rule/port |
|---|---|
| `istio-authorizationpolicy-cnpg-default.yaml` / `cnpg-default-allow` | `prom-kp-prometheus` → `9187` |
| `immich/istio-authorizationpolicies.yaml` / `immich-postgres-allow` | `prom-kp-prometheus` → `9187` |
| `immich/istio-authorizationpolicies.yaml` / `immich-server-allow` | `prom-kp-prometheus` → `8081`, `8082` |
| `thanos/istio-authorizationpolicies.yaml` / `thanos-query-allow` | `prom-kp-prometheus` → `9090` |
| `thanos/istio-authorizationpolicies.yaml` / `thanos-receive-router-allow` | `prom-kp-prometheus` → `19291` and separate `10902` |
| `thanos/istio-authorizationpolicies.yaml` / `thanos-store-allow` | `prom-kp-prometheus` → `10902` |
| `thanos/istio-authorizationpolicies.yaml` / `thanos-compact-allow` | `prom-kp-prometheus` → `10902` |
| `thanos/istio-authorizationpolicies.yaml` / `thanos-receive-controller-allow` | `prom-kp-prometheus` → `8080` |
| `thanos/istio-authorizationpolicies.yaml` / `thanos-receive-ingestor-default-allow` | `prom-kp-prometheus` → `10902` |
| both `thanos/*-memcached-allow` policies | `prom-kp-prometheus` → `9150` |

For each addition use the standard shape:

```yaml
  - from:
    - source:
        principals:
        - cluster.local/ns/monitoring/sa/prom-kp-prometheus
    to:
    - operation:
        ports: ["<destination-port>"]
```

Update the AP header comments to note `prom-kp-prometheus` is pre-staged while `ipBlock` remains for rollback and for LAN/other callers.

- [x] **Step 4: Add outer-only 15008 NetworkPolicy rules to the nine remaining destination NPs.**

In `cluster.default.yaml` (`NetworkPolicy/cnpg-default`), `immich/networkpolicies.yaml` (`NetworkPolicy/immich-server` and `NetworkPolicy/immich-postgres`), and `thanos/networkpolicies.yaml` (`thanos-store`, `thanos-compact`, `thanos-receive-controller`, `thanos-receive-ingestor-default`, `thanos-caching-bucket-memcached`, `thanos-index-cache-memcached`), add the same outer-only rule used in Task 3:

```yaml
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: monitoring
          podSelector:
            matchLabels:
              app.kubernetes.io/name: prometheus
      ports:
        - protocol: TCP
          port: 15008
```

Do not add it to `thanos-receive-router` (already present from Task 3) and do not pair inner ports with `15008`. Keep all inner/link-local rules. These rules are inert while kp is unmeshed.

- [x] **Step 5: Assert, validate, commit, and open the PR.**

```bash
yq '.spec.rules[]?.to[]?.operation.ports' istio-authorizationpolicy-prometheus.yaml
for f in istio-authorizationpolicy-cnpg-default.yaml immich/istio-authorizationpolicies.yaml thanos/istio-authorizationpolicies.yaml; do
  rg -n 'prom-kp-prometheus|ipBlocks|ports:' "$f" | head -120
done
for f in cluster.default.yaml immich/networkpolicies.yaml thanos/networkpolicies.yaml; do
  yq 'select(.kind=="NetworkPolicy") | [.metadata.name, ([.spec.ingress[].ports[]?.port]|join(","))] | @tsv' "$f"
done
while read -r f name; do
  yq -e "select(.kind==\"NetworkPolicy\" and .metadata.name==\"$name\") | ([.spec.ingress[] | select([.ports[]?.port] | any_c(. == 15008)) | .from[] | select(.namespaceSelector.matchLabels[\"kubernetes.io/metadata.name\"] == \"monitoring\" and .podSelector.matchLabels[\"app.kubernetes.io/name\"] == \"prometheus\")] | length == 1)" "$f" >/dev/null || { echo "15008 Prometheus source selector mismatch $f/$name"; false; }
done <<'EOF'
cluster.default.yaml cnpg-default
immich/networkpolicies.yaml immich-server
immich/networkpolicies.yaml immich-postgres
thanos/networkpolicies.yaml thanos-store
thanos/networkpolicies.yaml thanos-compact
thanos/networkpolicies.yaml thanos-receive-controller
thanos/networkpolicies.yaml thanos-receive-ingestor-default
thanos/networkpolicies.yaml thanos-caching-bucket-memcached
thanos/networkpolicies.yaml thanos-index-cache-memcached
EOF
git add istio-authorizationpolicy-prometheus.yaml istio-authorizationpolicy-cnpg-default.yaml immich/istio-authorizationpolicies.yaml thanos/istio-authorizationpolicies.yaml cluster.default.yaml immich/networkpolicies.yaml thanos/networkpolicies.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "feat(istio): pre-stage prometheus-kp authorization policies"
git push -u origin feat/istio-prom-kp-policy
gh pr create --base main --head feat/istio-prom-kp-policy \
  --title "feat(istio): pre-stage prometheus-kp authorization policies" \
  --body "Adds the Prometheus kp ALLOW policy (design rule 2 open 9090, self principal 8080), the prom-kp-prometheus principal on every Phase 1 meshed destination port, and pre-stages outer-only 15008 rules from monitoring Prometheus pods on the nine remaining CNPG/Immich/Thanos NetworkPolicies while keeping all existing ipBlock and inner fallbacks. No capture yet. Spec: docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers-design.md"
```

Expected: every listed principal/port is present; all existing `ipBlock` rules remain; the nine remaining destination NPs include `15008` with the monitoring Prometheus source selector (router already from Task 3); validators pass. Wait for merge and ArgoCD sync (`vmubtkube-a`, `immich`, `thanos`); verify APs `ZtunnelAccepted=True`, kp still unmeshed with 200/200 targets up, and all 10 destination NPs show `15008`.

- [x] **Step 6: Rollback.**

Revert the PR; policies and pre-staged `15008` rules are inert while kp is uncaptured. Verify no capture/label change.

**Completion gate:** PR merged; all destination principals and kp AP live and accepted; all 10 destination NP `15008` rules live/inert; no IP rules removed yet.

---

### Task 6: Capture `prometheus-prom-kp-prometheus`

**Files:**
- Modify: `application.kube-prometheus.yaml` (`prometheus.prometheusSpec.podMetadata.labels["istio.io/dataplane-mode"]: ambient`; add a comment that automount stays on for Kubernetes SD)

**Interfaces:**
- Consumes: Task 5 policies and pre-staged destination NP `15008` rules (all 10 destination NPs have `15008`; router from Task 3, remaining nine from Task 5); `application.kube-prometheus.yaml` Helm values `prometheus.prometheusSpec`.
- Produces: both kp pods ambient with SA `prom-kp-prometheus`/automount true; no NetworkPolicy file changes (all destination `15008` rules are already pre-staged and inert); existing inner rules and all `ipBlock` rules remain.

- [x] **Step 1: Branch and record baseline.**

```bash
git fetch origin
git worktree add .worktrees/istio-prom-kp-capture -b feat/istio-prom-kp-capture origin/main
cd .worktrees/istio-prom-kp-capture
kubectl config current-context
kubectl -n monitoring get sts prometheus-prom-kp-prometheus -o json \
  | jq -r '.spec.template.spec | [.serviceAccountName,(.automountServiceAccountToken|tostring)] | @tsv'
kubectl -n monitoring get pods -l app.kubernetes.io/name=prometheus,prometheus=prom-kp-prometheus -o json \
  | jq -r '.items[] | [.metadata.name,.metadata.uid,.spec.serviceAccountName,(.metadata.labels["istio.io/dataplane-mode"]//"-")] | @tsv'
# Save baseline target/tenant evidence: 200 targets up, 26 meshed, all 3 tenants fresh/failed 0.
```

Expected: kp pods unmeshed, SA `prom-kp-prometheus`, automount true; ext captured; Task 5 policies and all 10 destination NP `15008` rules live. Stop if not.

- [x] **Step 2: Add the podMetadata label.**

In `application.kube-prometheus.yaml`, under `spec.source.helm.valuesObject.prometheus.prometheusSpec` add:

```yaml
            podMetadata:
              labels:
                istio.io/dataplane-mode: ambient
```

(Keep `automountServiceAccountToken` at its existing default true; add a comment that the token is required for Kubernetes SD.)

Do not change any NetworkPolicy; destination `15008` rules were pre-staged in Tasks 3 and 5.

- [x] **Step 3: Assert, validate, commit, and open the PR.**

```bash
yq '.spec.source.helm.valuesObject.prometheus.prometheusSpec.podMetadata.labels["istio.io/dataplane-mode"]' application.kube-prometheus.yaml
git add application.kube-prometheus.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
sh .ci/validate-helm.sh
git commit -m "feat(istio): capture prometheus-prom-kp-prometheus in ambient mode"
git push -u origin feat/istio-prom-kp-capture
gh pr create --base main --head feat/istio-prom-kp-capture \
  --title "feat(istio): capture prometheus-prom-kp-prometheus in ambient mode" \
  --body "Adds the ambient podMetadata label to the kp Prometheus CR. The pre-staged destination NetworkPolicy 15008 rules from Tasks 3 and 5 cover HBONE; inner/ipBlock fallbacks stay through Phase 1 retirement. Spec: docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers-design.md"
```

Expected: `podMetadata.labels` ambient; validators pass (record known local Helm-only immich failure if it is the sole failure). Wait for merge, ArgoCD `kube-prometheus` Synced/Healthy, and StatefulSet rollout.

- [x] **Step 4: Post-merge live verification.**

```bash
kubectl -n argocd get application kube-prometheus -o jsonpath='{.status.sync.status}{"\t"}{.status.health.status}{"\n"}'
kubectl -n monitoring rollout status statefulset/prometheus-prom-kp-prometheus --timeout=15m
kubectl -n monitoring get pods -l app.kubernetes.io/name=prometheus -o json \
  | jq -r '.items[] | [.metadata.name,.metadata.uid,.spec.serviceAccountName,(.spec.automountServiceAccountToken|tostring),.metadata.labels["istio.io/dataplane-mode"],(.metadata.annotations["ambient.istio.io/redirection"]//"missing")] | @tsv'
# Filtered ztunnel dump: all 4 Prometheus pods HBONE, identities prom-kp-prometheus / prometheus-ext
ZT=$(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
kubectl -n istio-system port-forward "pod/$ZT" 15000:15000 >/tmp/ztunnel-pf.log 2>&1 & ZTPF=$!
trap 'kill "$ZTPF" 2>/dev/null || true; rm -f /tmp/ztunnel-pf.log' EXIT
sleep 2
curl -fsS http://127.0.0.1:15000/config_dump | jq -r '.workloads[] | select(.namespace=="monitoring" and (.serviceAccount=="prom-kp-prometheus" or .serviceAccount=="prometheus-ext")) | [.name,.serviceAccount,.protocol] | @tsv' | sort
kill "$ZTPF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/ztunnel-pf.log
# Per-pod target/remote-write/alertmanager checks and meshed count (use unique ports/traps)
for spec in "prometheus-prom-kp-prometheus-0 19090" "prometheus-prom-kp-prometheus-1 19091"; do
  set -- $spec; pod=$1; port=$2
  kubectl -n monitoring port-forward "pod/$pod" "$port:9090" >/tmp/prom-pf.log 2>&1 & PF=$!
  trap 'kill "$PF" 2>/dev/null || true; rm -f /tmp/prom-pf.log' EXIT
  sleep 1
  curl -fsSG "http://127.0.0.1:$port/api/v1/query" --data-urlencode 'query=count(up == 1)' | jq -e --arg p "$pod" '{pod:$p, n:(.data.result[0].value[1]//"0")}'
  curl -fsSG "http://127.0.0.1:$port/api/v1/query" --data-urlencode 'query=count(up{job=~"default/postgres|immich/postgres|immich-server|envoy|thanos-.*|caching-bucket-memcached-metrics|index-cache-memcached-metrics|thanos/thanos-receive-controller"} == 1)' | jq -e --arg p "$pod" '{pod:$p, n:(.data.result[0].value[1]//"0")}'
  curl -fsSG "http://127.0.0.1:$port/api/v1/query" --data-urlencode 'query=increase(prometheus_remote_storage_samples_failed_total[5m])' | jq -e '(.status=="success") and (.data.result|length)>0 and all(.data.result[]; (.value[1]|tonumber)==0)' >/dev/null
  curl -fsSG "http://127.0.0.1:$port/api/v1/query" --data-urlencode 'query=increase(prometheus_remote_storage_samples_retried_total[5m])' | jq -e '(.status=="success") and (.data.result|length)>0 and all(.data.result[]; (.value[1]|tonumber)==0)' >/dev/null
  curl -fsSG "http://127.0.0.1:$port/api/v1/query" --data-urlencode 'query=time() - prometheus_remote_storage_queue_highest_sent_timestamp_seconds' | jq -e '(.status=="success") and (.data.result|length)>0 and all(.data.result[]; (.value[1]|tonumber)<120)' >/dev/null
  curl -fsSG "http://127.0.0.1:$port/api/v1/query" --data-urlencode 'query=prometheus_remote_storage_samples_pending' | jq -e '(.status=="success") and (.data.result|length)>0' >/dev/null
  curl -fsS "http://127.0.0.1:$port/api/v1/alertmanagers" | jq -c '[.data.activeAlertmanagers[].url]'
  curl -fsSG "http://127.0.0.1:$port/api/v1/query" --data-urlencode 'query=ALERTS{alertname="IstioPodNotCaptured"}' | jq -e '.data.result | length == 0'
  curl -fsS "http://127.0.0.1:$port/api/v1/targets" | jq -r '.data.activeTargets[] | [.labels.namespace,.labels.pod,.health] | @tsv' > "/tmp/targets-$pod.tsv"
  kill "$PF" 2>/dev/null || true; wait "$PF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/prom-pf.log
done
# Direct LAN endpoint (not port-forward) must answer read-only readiness.
curl -fsS --max-time 8 http://prometheus.k8s.somemissing.info:9090/-/ready | grep -qx 'Prometheus Server is Ready.'
# Thanos tenant freshness, no warnings, and ztunnel allowed logs
kubectl -n thanos port-forward svc/thanos-query 19095:9090 >/tmp/tq-pf.log 2>&1 & TQ=$!
trap 'kill "$TQ" 2>/dev/null || true; rm -f /tmp/tq-pf.log' EXIT
sleep 1
for c in vmubtkube-a ext docker01; do
  curl -fsSG http://127.0.0.1:19095/api/v1/query --data-urlencode "query=count(up{cluster=\"$c\"})" | jq -c --arg c "$c" '{tenant:$c,status,n:(.data.result[0].value[1]//"0"),warnings:(.warnings//[])}'
  curl -fsSG http://127.0.0.1:19095/api/v1/query --data-urlencode "query=time() - max(timestamp(up{cluster=\"$c\"}))" | jq -c --arg c "$c" '{tenant:$c,age:(.data.result[0].value[1]//"missing")}'
done
for pair in "vmubtkube-a prometheus-prom-kp-prometheus-0 prometheus-prom-kp-prometheus-1" "ext prometheus-ext-0 prometheus-ext-1"; do
  set -- $pair; c=$1; a=$2; b=$3
  curl -fsSG http://127.0.0.1:19095/api/v1/query \
    --data-urlencode "query=time() - max by (prometheus_replica) (timestamp(up{cluster=\"$c\"}))" \
    --data-urlencode 'dedup=false' \
    | jq -e --arg a "$a" --arg b "$b" '(.status=="success") and ((.warnings//[])|length)==0 and (([.data.result[].metric.prometheus_replica]|sort)==([$a,$b]|sort)) and all(.data.result[]; (.value[1]|tonumber)<600)' >/dev/null
done
kill "$TQ" 2>/dev/null || true; trap - EXIT; rm -f /tmp/tq-pf.log
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=15m --tail=4000 \
  | grep -E 'src[.]identity="spiffe://cluster[.]local/ns/monitoring/sa/prom-kp-prometheus"|allow policies exist, but none allowed' | tail -100
kubectl -n monitoring port-forward pod/prometheus-prom-kp-prometheus-0 19090:9090 >/tmp/prom-pf.log 2>&1 & PF=$!
trap 'kill "$PF" 2>/dev/null || true; rm -f /tmp/prom-pf.log' EXIT
sleep 1
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=count(count by (namespace,pod,uid) (kube_pod_annotations{annotation_ambient_istio_io_redirection="enabled"} == 1))' | jq -r '.data.result[0].value[1]'
kill "$PF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/prom-pf.log
# All discovered targets for pods currently labeled ambient must be up (no down target).
kubectl get pods -A -l istio.io/dataplane-mode=ambient -o json | jq -r '.items[]|select(.status.phase=="Running")|[.metadata.namespace,.metadata.name]|@tsv' | sort > /tmp/current-ambient-running.tsv
for f in /tmp/targets-prometheus-prom-kp-prometheus-0.tsv /tmp/targets-prometheus-prom-kp-prometheus-1.tsv; do
  while IFS=$'\t' read -r ns podname health; do
    grep -qF "$ns"$'\t'"$podname" /tmp/current-ambient-running.tsv || continue
    [ "$health" = up ] || { echo "down ambient target $ns/$podname in $f"; false; }
  done < "$f"
done
```

Expected: both kp pods ambient, redirection enabled, SA `prom-kp-prometheus`, automount true; all four Prometheus pods HBONE; per-replica target inventory matches the live baseline and independently expected inventory (plan-time baseline 200), the Phase 0 destination regression subset (26 baseline targets) is up, and all active targets for currently ambient pods up on both replicas; nonempty remote-write series with zero 5m failed/retried increase and fresh sent timestamp; active Alertmanager URL present; `IstioPodNotCaptured` empty on both replicas; all three Thanos tenants have data/freshness <600s/no warnings and Thanos with `dedup=false` shows both kp and both ext writers fresh; Kubernetes SD/apiserver and all unmeshed/external targets remain up; direct LAN `prometheus.k8s.somemissing.info:9090/-/ready` answers ready; ztunnel allowed logs show kp principal to CPG/Immich/Thanos destinations and no production deny logs. Mark idle flows as idle rather than verified. Run the ztunnel capacity check recipe and record results; stop if CPU >0.4 cores, memory >400Mi, or sustained throttling. Allow the rolling rollout's transient `8080` self-scrape gap to settle before judging failures.

- [x] **Step 5: Rollback.**

Revert the capture PR; kp pods roll unmeshed; Task 5 principal + existing IP fallbacks, inner NP rules, and pre-staged `15008` rules remain, so plaintext scrapes resume. Verify 200/200 targets, all 3 tenants, and capture alert state after rollout. Do not remove Task 5 policies while kp remains captured.

**Completion gate:** PR merged; both kp replicas captured and verified; targets/tenants/Alertmanager/OTel/unmeshed scrapes healthy; ztunnel capacity recorded; capture alert quiet; no unexplained denies.

---

### Task 7: Pre-stage Grafana and Alertmanager policies

**Files:**
- Create: `istio-authorizationpolicy-grafana.yaml`
- Create: `istio-authorizationpolicy-alertmanager.yaml`
- Modify: `thanos/istio-authorizationpolicies.yaml` (add `prom-grafana` → `9090` to `thanos-query-allow`)

**Interfaces:**
- Consumes: live `prom-grafana` SA/pod labels; `alertmanager` labels; existing `thanos-query-allow` rule with `prom-kp-prometheus` and `ipBlock`; both Prometheus SAs; Grafana's `prom-kp-grafana-datasource` ConfigMap pointing at `prom-kp-alertmanager.monitoring:9093`.
- Produces: Grafana ALLOW open `3000`; Alertmanager ALLOW principals `prom-kp-prometheus`/`prometheus-ext`/`prom-grafana` → `9093`, `prom-kp-prometheus` → `8080`; query principal `prom-grafana -> 9090`. Inert until Tasks 8 and 15.

- [x] **Step 1: Branch/preconditions.**

```bash
git fetch origin
git worktree add .worktrees/istio-grafana-alertmanager-policy -b feat/istio-grafana-alertmanager-policy origin/main
cd .worktrees/istio-grafana-alertmanager-policy
kubectl config current-context
kubectl -n monitoring get pods -l app.kubernetes.io/name=grafana -o json | jq -r '.items[] | [.metadata.name,.spec.serviceAccountName,(.spec.automountServiceAccountToken|tostring)] | @tsv'
kubectl -n monitoring get pods -l app.kubernetes.io/name=alertmanager -o json | jq -r '.items[] | [.metadata.name,.spec.serviceAccountName,(.spec.automountServiceAccountToken|tostring)] | @tsv'
test -n "$(kubectl -n monitoring get pods -l app.kubernetes.io/name=grafana,app.kubernetes.io/instance=prom -o name)" || { echo "grafana AP selector labels missing on live pod"; false; }
test -n "$(kubectl -n monitoring get pods -l app.kubernetes.io/name=alertmanager,app.kubernetes.io/instance=prom-kp-alertmanager -o name)" || { echo "alertmanager AP selector labels missing on live pod"; false; }
```

Expected: Task 6 merged/verified; Grafana unmeshed SA `prom-grafana` and live AP selector labels `app.kubernetes.io/name=grafana,app.kubernetes.io/instance=prom`; Alertmanager unmeshed SA `prom-kp-alertmanager` automount false and live AP selector labels `app.kubernetes.io/name=alertmanager,app.kubernetes.io/instance=prom-kp-alertmanager`.

- [x] **Step 2: Create both ALLOW policies and add the query principal.**

Create `istio-authorizationpolicy-grafana.yaml`:

```yaml
# Grafana serves its HTTPS UI on pod port 3000 (Service 443 -> 3000).
# Design rule 2 LAN port stays open; it also covers Prometheus scrape and
# sidecar self-reload. No gossip/profiling (9094/6060) allowance.
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: grafana-allow
  namespace: monitoring
spec:
  selector:
    matchLabels:
      app.kubernetes.io/name: grafana
      app.kubernetes.io/instance: prom
  action: ALLOW
  rules:
  - to:
    - operation:
        ports: ["3000"]
```

Create `istio-authorizationpolicy-alertmanager.yaml`:

```yaml
# Alertmanager is cluster-only (no LAN hostname). Both Prometheus instances
# and Grafana's Alertmanager datasource call 9093; kp scrapes the
# config-reloader metrics on 8080. 9094 gossip is not allowed: replicas=1,
# and scaling >1 is a future exception.
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: alertmanager-allow
  namespace: monitoring
spec:
  selector:
    matchLabels:
      app.kubernetes.io/name: alertmanager
      app.kubernetes.io/instance: prom-kp-alertmanager
  action: ALLOW
  rules:
  - from:
    - source:
        principals:
        - cluster.local/ns/monitoring/sa/prom-kp-prometheus
        - cluster.local/ns/monitoring/sa/prometheus-ext
        - cluster.local/ns/monitoring/sa/prom-grafana
    to:
    - operation:
        ports: ["9093"]
  - from:
    - source:
        principals:
        - cluster.local/ns/monitoring/sa/prom-kp-prometheus
    to:
    - operation:
        ports: ["8080"]
```

In `thanos/istio-authorizationpolicies.yaml`, add to `thanos-query-allow` a principal rule for `cluster.local/ns/monitoring/sa/prom-grafana` → `9090` (keep existing kp principal and both `ipBlock` and design rule 2 forthcoming open rule until Task 16).

- [x] **Step 3: Assert, validate, commit, and open the PR.**

```bash
yq '.spec.rules' istio-authorizationpolicy-grafana.yaml
yq '.spec.rules' istio-authorizationpolicy-alertmanager.yaml
yq 'select(.kind=="AuthorizationPolicy" and .metadata.name=="alertmanager-allow") | [.spec.rules[].from[]?.source.principals[]?] | @json' istio-authorizationpolicy-alertmanager.yaml
yq -e 'select(.kind=="AuthorizationPolicy" and .metadata.name=="grafana-allow") | (.spec.rules|length)==1 and (.spec.rules[0].from==null) and ([.spec.rules[0].to[]?.operation.ports[]?] | any_c(tostring == "3000"))' istio-authorizationpolicy-grafana.yaml >/dev/null || { echo "grafana-allow assertion failed"; false; }
yq -e 'select(.kind=="AuthorizationPolicy" and .metadata.name=="alertmanager-allow") | [.spec.rules[] | select(.from[]?.source.principals[]? == "cluster.local/ns/monitoring/sa/prom-grafana") | .to[]?.operation.ports[]?] | any_c(tostring == "9093")' istio-authorizationpolicy-alertmanager.yaml >/dev/null || { echo "alertmanager prom-grafana principal assertion failed"; false; }
yq -e 'select(.kind=="AuthorizationPolicy" and .metadata.name=="thanos-query-allow") | [.spec.rules[] | select(.from[]?.source.principals[]? == "cluster.local/ns/monitoring/sa/prom-grafana") | .to[]?.operation.ports[]?] | any_c(tostring == "9090")' thanos/istio-authorizationpolicies.yaml >/dev/null || { echo "thanos-query prom-grafana principal assertion failed"; false; }
yq -e 'select(.kind=="Prometheus" and .metadata.name=="ext") | .spec.podMetadata.labels["istio.io/dataplane-mode"] == "ambient"' prometheus-ext.yaml >/dev/null || { echo "ext no longer ambient"; false; }
git add istio-authorizationpolicy-grafana.yaml istio-authorizationpolicy-alertmanager.yaml thanos/istio-authorizationpolicies.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "feat(istio): pre-stage Grafana and Alertmanager policies"
git push -u origin feat/istio-grafana-alertmanager-policy
gh pr create --base main --head feat/istio-grafana-alertmanager-policy \
  --title "feat(istio): pre-stage Grafana and Alertmanager policies" \
  --body "Pre-stages Grafana design rule 2 open 3000 policy, Alertmanager principal policies for both Prometheus instances and Grafana's Alertmanager datasource (9093) plus kp reloader scrape (8080), and the prom-grafana principal on thanos-query. No capture yet. Spec: docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers-design.md"
```

Expected: policy assertions pass including `prom-grafana` on Alertmanager `9093`; validators pass; wait for merge/sync and verify three APs accepted; Grafana/Alertmanager still unmeshed; 200/15 targets unchanged.

- [x] **Step 4: Rollback.**

Revert the PR; policies are inert; no capture change.

**Completion gate:** PR merged; Grafana/Alertmanager/thanos-query policies accepted; no captures yet.

---

### Task 8: Capture Grafana

**Files:**
- Modify: `application.kube-prometheus.yaml` (`grafana.podLabels: {istio.io/dataplane-mode: ambient}`)

**Interfaces:**
- Consumes: Task 7 `grafana-allow`; both Prometheus captured; Grafana StatefulSet `prom-grafana`; no Grafana NP.
- Produces: `prom-grafana-0` ambient; `grafana-allow` active on port `3000`; Prometheus scrape and LAN HTTPS remain reachable; no NP change.

- [x] **Step 1: Branch/preconditions.**

```bash
git fetch origin
git worktree add .worktrees/istio-grafana-capture -b feat/istio-grafana-capture origin/main
cd .worktrees/istio-grafana-capture
kubectl config current-context
kubectl -n monitoring get pods -l app.kubernetes.io/name=grafana -o json | jq -r '.items[] | [.metadata.name,.spec.serviceAccountName,(.spec.automountServiceAccountToken|tostring),(.metadata.labels["istio.io/dataplane-mode"]//"-")] | @tsv'
kubectl -n monitoring get authorizationpolicy grafana-allow -o yaml
kubectl -n monitoring get authorizationpolicy prometheus-prom-kp-prometheus-allow prometheus-ext-allow -o yaml | head -80
kubectl -n monitoring get configmap prom-kp-grafana-datasource -o json | jq -r '.data["datasource.yaml"]' | grep -A3 'type: alertmanager'
```

Expected: Task 7 merged; both Prometheus captured; Grafana unmeshed SA `prom-grafana` automount true; `grafana-allow` live; the live `prom-kp-grafana-datasource` ConfigMap contains the Alertmanager datasource `prom-kp-alertmanager.monitoring:9093`. If the ConfigMap check fails, stop and revise the spec/plan before enabling `prom-grafana` flow checks.

- [x] **Step 2: Add the Grafana pod label.**

In `application.kube-prometheus.yaml`, under `spec.source.helm.valuesObject.grafana` add:

```yaml
          podLabels:
            istio.io/dataplane-mode: ambient
```

Do not change Grafana's SA, automount, Service, TLS, sidecars or datasources.

- [x] **Step 3: Assert, validate, commit, and open the PR.**

```bash
yq '.spec.source.helm.valuesObject.grafana.podLabels["istio.io/dataplane-mode"]' application.kube-prometheus.yaml
git add application.kube-prometheus.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
sh .ci/validate-helm.sh
git commit -m "feat(istio): capture Grafana in ambient mode"
git push -u origin feat/istio-grafana-capture
gh pr create --base main --head feat/istio-grafana-capture \
  --title "feat(istio): capture Grafana in ambient mode" \
  --body "Adds grafana.podLabels istio.io/dataplane-mode=ambient. The pre-staged Grafana ALLOW policy opens design rule 2 LAN/scrape port 3000; no NetworkPolicy changes. Spec: docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers-design.md"
```

Expected: validators pass; wait for merge, ArgoCD kube-prometheus sync, and StatefulSet `prom-grafana` rollout.

- [x] **Step 4: Post-merge live verification.**

```bash
kubectl -n monitoring rollout status statefulset/prom-grafana --timeout=10m
kubectl -n monitoring get pod prom-grafana-0 -o json | jq -r '[.metadata.name,.spec.serviceAccountName,(.spec.automountServiceAccountToken|tostring),.metadata.labels["istio.io/dataplane-mode"],(.metadata.annotations["ambient.istio.io/redirection"]//"missing")] | @tsv'
kubectl -n monitoring port-forward pod/prometheus-prom-kp-prometheus-0 19090:9090 >/tmp/prom-pf.log 2>&1 & PF=$!
trap 'kill "$PF" 2>/dev/null || true; rm -f /tmp/prom-pf.log' EXIT
sleep 1
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=up{job=~".*prom-grafana.*"}' | jq -r '.data.result[] | [.metric.pod,.metric.instance,.value[1]] | @tsv'
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=ALERTS{alertname="IstioPodNotCaptured"}' | jq '.data.result | length'
kill "$PF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/prom-pf.log
kubectl -n monitoring port-forward svc/prom-grafana 19443:443 >/tmp/graf-pf.log 2>&1 & GF=$!
trap 'kill "$GF" 2>/dev/null || true; rm -f /tmp/graf-pf.log' EXIT
sleep 1
curl -fsSk https://127.0.0.1:19443/api/health | jq -c '{database:.database,version:(.version//"ok")}'
kill "$GF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/graf-pf.log
# Direct LAN HTTPS path (not port-forward) must return healthy.
curl -fsSk --max-time 8 https://grafana.k8s.somemissing.info/api/health | jq -e '.database == "ok"' >/dev/null
kubectl -n monitoring logs statefulset/prom-grafana --since=10m --all-containers=true | grep -Ei 'error|failed|reload' | tail -40 || true
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=10m --tail=2000 \
  | grep -E 'sa/prom-grafana|allow policies exist, but none allowed' | tail -50
```

Expected: Grafana pod ambient, redirection enabled, SA `prom-grafana`, automount true; ztunnel HBONE; `prom-grafana` ServiceMonitor `up == 1` (scrape uses port 3000); Grafana `/api/health` returns ok both via port-forward and directly through `https://grafana.k8s.somemissing.info/api/health`; sidecar logs show no sustained reload errors; `IstioPodNotCaptured` count 0; Prometheus→Grafana scrape and direct LAN HTTPS still work and ztunnel logs show allowed scrape connections (port-forward alone bypasses the LAN path and is not evidence). If `up != 1` or sidecar errors persist, stop.

- [x] **Step 5: Rollback.**

Revert the PR; Grafana StatefulSet rolls unmeshed. The `grafana-allow` AP stays inert; Prometheus (captured) still scrapes unmeshed Grafana via plaintext passthrough (existing `ipBlock`/LAN/no NP not needed because Grafana unmeshed no AP enforcement). Verify `prom-grafana` target up and UI health. Keep Task 7 policies until Grafana unmeshed.

**Completion gate:** PR merged; Grafana ambient; scrape target up; health/sidecar/ztunnel checks pass; capture alert quiet.

---

### Task 9: Pre-stage OTel identities and policies (no capture)

**Files:**
- Modify: `otel-agent-trace-connector.yaml` (add SA `otel-agent-trace-connector`; set Deployment `serviceAccountName` and `automountServiceAccountToken: false`; add `15008` and link-local `13133` rules to `NetworkPolicy/otel-agent-trace-connector`)
- Modify: `application.otel-collector-contour.yaml` (`serviceAccount.automountServiceAccountToken: false`; no Kubernetes API use)
- Create: `istio-authorizationpolicy-otel-agent-gateway.yaml`
- Create: `istio-authorizationpolicy-otel-agent-trace-connector.yaml`
- Create: `istio-authorizationpolicy-otel-collector.yaml`
- Create: `istio-authorizationpolicy-otel-collector-contour.yaml`
- Create: `istio-authorizationpolicy-otel-logs.yaml`
- Modify: `thanos/istio-authorizationpolicies.yaml` (add `otel-agent-trace-connector` principal → `19291` to router AP)
- Modify: `thanos/networkpolicies.yaml` (`NetworkPolicy/thanos-receive-router` add outer `15008` from connector pods)

**Interfaces:**
- Consumes: connector currently SA `default` and existing NetworkPolicy; central collector chart SA/labels; projectcontour collector chart SA/labels; logs DaemonSet chart SA/labels; gateway SA; router split AP and router NP `15008` from Task 3; both Prometheus captured (Task 6) so future 8888 principal works.
- Produces: new connector SA/automount false (unmeshed rollout), connector's own NP pre-staged with gateway/Prometheus `15008` and link-local `13133` allowances (inert until capture; kept through rollback), projectcontour collector automount false (unmeshed rollout), five OTel ALLOW policies live/inert, router AP connector principal on `19291`, router NP outer `15008` from connector pods (pre-staged/inert). No capture labels yet.

- [x] **Step 1: Branch/preconditions.**

```bash
git fetch origin
git worktree add .worktrees/istio-otel-policy -b feat/istio-otel-policy origin/main
cd .worktrees/istio-otel-policy
kubectl config current-context
kubectl -n monitoring get pods -l app.kubernetes.io/name=opentelemetry-collector -o json | jq -r '.items[] | [.metadata.name,.spec.serviceAccountName,(.spec.automountServiceAccountToken|tostring),(.metadata.labels["istio.io/dataplane-mode"]//"-")] | @tsv' | sort
kubectl -n monitoring get pods -l app=otel-agent-gateway -o json | jq -r '.items[] | [.metadata.name,.spec.serviceAccountName,(.spec.automountServiceAccountToken|tostring)] | @tsv'
kubectl -n monitoring get pods -l app=otel-agent-trace-connector -o json | jq -r '.items[] | [.metadata.name,.spec.serviceAccountName,(.spec.automountServiceAccountToken|tostring)] | @tsv'
kubectl -n projectcontour get pods -l app.kubernetes.io/name=opentelemetry-collector -o json | jq -r '.items[] | [.metadata.name,.spec.serviceAccountName,(.spec.automountServiceAccountToken|tostring)] | @tsv'
```

Expected: Task 8 merged; all OTel pods unmeshed; connector pods SA `default`; gateway SA `otel-agent-gateway`; central SA `otel-collector-opentelemetry-collector`; logs SA `otel-logs-opentelemetry-collector`; projectcontour SA `otel-collector` with automount true (no Kubernetes API use in its config).

- [x] **Step 2: Split the connector ServiceAccount and set projectcontour collector automount off.**

In `otel-agent-trace-connector.yaml`, add a `ServiceAccount` document (near the Deployment/ConfigMap docs):

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: otel-agent-trace-connector
  namespace: monitoring
```

Under the Deployment `spec.template.spec` set:

```yaml
      serviceAccountName: otel-agent-trace-connector
      automountServiceAccountToken: false
```

Keep the two-replica `RollingUpdate` (`maxSurge: 0`, `maxUnavailable: 1`) unchanged.

In `application.otel-collector-contour.yaml` under `spec.source.helm.valuesObject` add (the chart renders this into the pod template; no `kubernetesAttributes`/`k8s_attributes` config exists, so no API token is needed):

```yaml
        serviceAccount:
          automountServiceAccountToken: false
```

Keep `fullnameOverride`, mode, config, resources, ServiceMonitor, and rollout unchanged.

In the same `otel-agent-trace-connector.yaml`, add these ingress rules to `NetworkPolicy/otel-agent-trace-connector` while preserving the existing gateway `4317` and monitoring `8888` rules (this is pre-staged ahead of capture so the capture PR is label-only and rollback cannot strip allowances from still-captured replicas):

```yaml
    - from:
        - podSelector:
            matchLabels:
              app: otel-agent-gateway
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
          port: 15008
    - from:
        - ipBlock:
            cidr: 169.254.7.127/32
      ports:
        - protocol: TCP
          port: 13133
```

Update the NP comment to note it is workload-owned with pre-staged temporary allowances and will be deleted at retirement.

- [x] **Step 3: Create the five OTel AuthorizationPolicy files.**

`istio-authorizationpolicy-otel-agent-gateway.yaml`:

```yaml
# Gateway terminates TLS for external/LAN agents and unmeshed paseo. Rules:
# 4317/4318 are design rule 2 open; 8888 is Prometheus metrics only.
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: otel-agent-gateway-allow
  namespace: monitoring
spec:
  selector:
    matchLabels:
      app: otel-agent-gateway
  action: ALLOW
  rules:
  - to:
    - operation:
        ports: ["4317", "4318"]
  - from:
    - source:
        principals:
        - cluster.local/ns/monitoring/sa/prom-kp-prometheus
    to:
    - operation:
        ports: ["8888"]
```

`istio-authorizationpolicy-otel-agent-trace-connector.yaml`:

```yaml
# Tier-2 connector accepts only the tier-1 gateway on 4317 and Prometheus
# scrape on 8888. Inert until the connector capture change adds HBONE/probes.
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: otel-agent-trace-connector-allow
  namespace: monitoring
spec:
  selector:
    matchLabels:
      app: otel-agent-trace-connector
  action: ALLOW
  rules:
  - from:
    - source:
        principals:
        - cluster.local/ns/monitoring/sa/otel-agent-gateway
    to:
    - operation:
        ports: ["4317"]
  - from:
    - source:
        principals:
        - cluster.local/ns/monitoring/sa/prom-kp-prometheus
    to:
    - operation:
        ports: ["8888"]
```

`istio-authorizationpolicy-otel-collector.yaml` (central, namespace monitoring):

```yaml
# Central monitoring collector. 4317/4318 OTLP and 5140 TCP syslog
# (Service 514 -> pod 5140) are LAN-serving design rule 2 open ports; 8888 metrics
# is Prometheus-only. UDP syslog bypasses ztunnel.
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: otel-collector-allow
  namespace: monitoring
spec:
  selector:
    matchLabels:
      app.kubernetes.io/name: opentelemetry-collector
      app.kubernetes.io/instance: otel-collector
  action: ALLOW
  rules:
  - to:
    - operation:
        ports: ["4317", "4318", "5140"]
  - from:
    - source:
        principals:
        - cluster.local/ns/monitoring/sa/prom-kp-prometheus
    to:
    - operation:
        ports: ["8888"]
```

`istio-authorizationpolicy-otel-collector-contour.yaml` (namespace projectcontour):

```yaml
# Contour's in-namespace OTel collector receives only Envoy/authz OTLP on
# 4317 and Prometheus scrape on 8888; no LAN port.
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: otel-collector-allow
  namespace: projectcontour
spec:
  selector:
    matchLabels:
      app.kubernetes.io/name: opentelemetry-collector
      app.kubernetes.io/instance: otel-collector
  action: ALLOW
  rules:
  - from:
    - source:
        principals:
        - cluster.local/ns/projectcontour/sa/envoy
        - cluster.local/ns/projectcontour/sa/python-envoy-authz
    to:
    - operation:
        ports: ["4317"]
  - from:
    - source:
        principals:
        - cluster.local/ns/monitoring/sa/prom-kp-prometheus
    to:
    - operation:
        ports: ["8888"]
```

`istio-authorizationpolicy-otel-logs.yaml`:

```yaml
# Logs DaemonSet is scraped by Prometheus on 8888; outbound to HyperDX is
# passthrough until Phase 3.
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: otel-logs-allow
  namespace: monitoring
spec:
  selector:
    matchLabels:
      app.kubernetes.io/name: opentelemetry-collector
      app.kubernetes.io/instance: otel-logs
  action: ALLOW
  rules:
  - from:
    - source:
        principals:
        - cluster.local/ns/monitoring/sa/prom-kp-prometheus
    to:
    - operation:
        ports: ["8888"]
```

- [x] **Step 4: Add the connector principal on the Thanos router AP and pre-stage router NP 15008.**

In `thanos/istio-authorizationpolicies.yaml` under `thanos-receive-router-allow`, add a principal rule:

```yaml
    - from:
        - source:
            principals:
              - cluster.local/ns/monitoring/sa/otel-agent-trace-connector
      to:
        - operation:
            ports:
              - "19291"
```

Keep existing ext/kp principals and both `ipBlock` rules.

In `thanos/networkpolicies.yaml` under `NetworkPolicy/thanos-receive-router` add (keeping existing 19291/monitoring Prometheus/link-local rules):

```yaml
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: monitoring
          podSelector:
            matchLabels:
              app: otel-agent-trace-connector
      ports:
        - protocol: TCP
          port: 15008
```

This destination rule is inert while the connector is unmeshed and moves with the pre-stage policy change so the connector capture PR only modifies `otel-agent-trace-connector.yaml`.

- [x] **Step 5: Assert, validate, commit, and open the PR.**

```bash
yq -e 'select(.kind=="ServiceAccount" and .metadata.name=="otel-agent-trace-connector") | .metadata.name == "otel-agent-trace-connector"' otel-agent-trace-connector.yaml >/dev/null
yq -e 'select(.kind == "Deployment" and .metadata.name == "otel-agent-trace-connector") | .spec.template.spec | (.serviceAccountName == "otel-agent-trace-connector") and (.automountServiceAccountToken == false)' otel-agent-trace-connector.yaml >/dev/null
yq -e 'select(.kind=="NetworkPolicy" and .metadata.name=="otel-agent-trace-connector") |
  ([.spec.ingress[] | select([.ports[]?.port] | any_c(. == 15008))] | length == 2) and
  ([.spec.ingress[] | select([.ports[]?.port] | any_c(. == 15008)) | .from[] | select(.podSelector.matchLabels.app == "otel-agent-gateway")] | length == 1) and
  ([.spec.ingress[] | select([.ports[]?.port] | any_c(. == 15008)) | .from[] | select(.namespaceSelector.matchLabels["kubernetes.io/metadata.name"] == "monitoring" and .podSelector.matchLabels["app.kubernetes.io/name"] == "prometheus")] | length == 1) and
  ([.spec.ingress[] | select([.ports[]?.port] | any_c(. == 13133)) | .from[] | select(.ipBlock.cidr == "169.254.7.127/32")] | length == 1)' otel-agent-trace-connector.yaml >/dev/null || { echo "connector NP source selector mismatch"; false; }
yq -e '.spec.source.helm.valuesObject.serviceAccount.automountServiceAccountToken == false' application.otel-collector-contour.yaml >/dev/null
for f in istio-authorizationpolicy-otel-agent-gateway.yaml istio-authorizationpolicy-otel-agent-trace-connector.yaml istio-authorizationpolicy-otel-collector.yaml istio-authorizationpolicy-otel-collector-contour.yaml istio-authorizationpolicy-otel-logs.yaml; do
  yq 'select(.kind=="AuthorizationPolicy") | [.metadata.namespace,.metadata.name,([.spec.rules[].to[]?.operation.ports[]?]|join(","))] | @tsv' "$f"
done
yq 'select(.kind=="AuthorizationPolicy" and .metadata.name=="thanos-receive-router-allow") | .spec.rules[]?.from[]?.source.principals' thanos/istio-authorizationpolicies.yaml
yq -e 'select(.kind=="NetworkPolicy" and .metadata.name=="thanos-receive-router") |
  ([.spec.ingress[] | select([.ports[]?.port] | any_c(. == 15008))] | length == 2) and
  ([.spec.ingress[] | select([.ports[]?.port] | any_c(. == 15008)) | .from[] | select(.podSelector.matchLabels.app == "otel-agent-trace-connector")] | length == 1) and
  ([.spec.ingress[] | select([.ports[]?.port] | any_c(. == 15008)) | .from[] | select(.namespaceSelector.matchLabels["kubernetes.io/metadata.name"] == "monitoring" and .podSelector.matchLabels["app.kubernetes.io/name"] == "prometheus")] | length == 1)' thanos/networkpolicies.yaml >/dev/null || { echo "router 15008 source selector mismatch"; false; }
git add otel-agent-trace-connector.yaml application.otel-collector-contour.yaml istio-authorizationpolicy-otel-agent-gateway.yaml istio-authorizationpolicy-otel-agent-trace-connector.yaml istio-authorizationpolicy-otel-collector.yaml istio-authorizationpolicy-otel-collector-contour.yaml istio-authorizationpolicy-otel-logs.yaml thanos/istio-authorizationpolicies.yaml thanos/networkpolicies.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
sh .ci/validate-helm.sh
git commit -m "feat(istio): pre-stage OTel identities and authorization policies"
git push -u origin feat/istio-otel-policy
gh pr create --base main --head feat/istio-otel-policy \
  --title "feat(istio): pre-stage OTel identities and authorization policies" \
  --body "Splits the trace connector to its own automount-off ServiceAccount, turns off projectcontour collector automount (no Kubernetes API use), pre-stages the five OTel ALLOW policies (design rule 2 LAN OTLP/syslog/gateway ports; principal-only 8888/envoy/authz/connector), adds the connector principal on Thanos router 19291, and pre-stages the connector NetworkPolicy 15008/link-local 13133 rules plus the router NetworkPolicy outer 15008 rule from connector pods. No workload is captured yet. Spec: docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers-design.md"
```

Expected: connector Deployment shows new SA/false and its NP ports include `15008`, `13133`, `4317`, `8888`; projectcontour chart value is false; all five APs exist with expected namespaces/ports; router has connector principal and NP `15008`; validators pass (record known local Helm-only immich failure if it is the sole failure). Schedule the connector rollout during low activity because this SA split roll flushes active turns/splits traces; record expected shutdown/split behavior. Wait for merge/sync (`vmubtkube-a`, `thanos`, and chart Applications); verify connector pods and projectcontour collector pods rolled **unmeshed** with their new automount settings and no errors; all 14 in-scope OTel targets up (1 central + 1 projectcontour + 8 otel-logs + 2 gateway + 2 connector) plus unchanged hyperdx target; APs accepted; no capture yet.

- [x] **Step 6: Rollback.**

Revert PR; connector rollout returns to `default` SA unmeshed, projectcontour automount returns to true unmeshed, policies and router/connector NP pre-staged rules are removed; router IP fallback remains. Verify OTel traffic/targets unchanged.

**Completion gate:** PR merged; connector SA split and projectcontour automount-off verified unmeshed; five OTel APs + router connector principal + router NP `15008` + connector NP temporary allowances live/accepted/inert; no captures yet.

---

### Task 10: Capture `otel-agent-gateway`

**Files:** Modify `otel-agent-gateway.yaml` (add `istio.io/dataplane-mode: ambient` under `Deployment.spec.template.metadata.labels`).

**Interfaces:** Consumes Task 9 `otel-agent-gateway-allow`; gateway SA `otel-agent-gateway` (automount unset/true); no NP on gateway. Produces gateway pods ambient; `4317/4318` design rule 2 open; `8888` principal-only; connector still unmeshed and its NP admits gateway plaintext `4317`.

- [x] **Step 1: Branch/preconditions.**

```bash
git fetch origin
git worktree add .worktrees/istio-otel-gateway-capture -b feat/istio-otel-gateway-capture origin/main
cd .worktrees/istio-otel-gateway-capture
kubectl config current-context
kubectl -n monitoring get pods -l app=otel-agent-gateway -o json | jq -r '.items[] | [.metadata.name,.spec.serviceAccountName,(.spec.automountServiceAccountToken|tostring),(.metadata.labels["istio.io/dataplane-mode"]//"-")] | @tsv'
kubectl -n monitoring get authorizationpolicy otel-agent-gateway-allow -o yaml
```

Expected: Task 9 merged; gateway pods unmeshed SA `otel-agent-gateway`; AP live.

- [x] **Step 2: Add the ambient pod label.**

In `otel-agent-gateway.yaml`, under `Deployment.spec.template.metadata.labels` add `istio.io/dataplane-mode: ambient` (alongside `app` and `app.kubernetes.io/part-of`). Do not set automount false (EndpointSlice watch requires token).

- [x] **Step 3: Assert, validate, commit, open PR.**

```bash
yq 'select(.kind=="Deployment" and .metadata.name=="otel-agent-gateway") | .spec.template.metadata.labels["istio.io/dataplane-mode"]' otel-agent-gateway.yaml
git add otel-agent-gateway.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "feat(istio): capture otel-agent-gateway in ambient mode"
git push -u origin feat/istio-otel-gateway-capture
gh pr create --base main --head feat/istio-otel-gateway-capture \
  --title "feat(istio): capture otel-agent-gateway in ambient mode" \
  --body "Adds the ambient pod label to the tier-1 OTel gateway. Design rule 2 open 4317/4318 preserves external/LAN and paseo ingest; 8888 is Prometheus-only. Connector remains unmeshed and accepts gateway plaintext 4317 through its existing NP. Spec: docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers-design.md"
```

Expected: validators pass; wait for ArgoCD `vmubtkube-a` sync and Deployment rollout.

- [x] **Step 4: Post-merge verification.**

```bash
kubectl -n monitoring rollout status deploy/otel-agent-gateway --timeout=10m
kubectl -n monitoring get pods -l app=otel-agent-gateway -o json | jq -r '.items[] | [.metadata.name,.spec.serviceAccountName,(.spec.automountServiceAccountToken|tostring),.metadata.labels["istio.io/dataplane-mode"],(.metadata.annotations["ambient.istio.io/redirection"]//"missing")] | @tsv'
# Filtered ztunnel: gateway HBONE SA otel-agent-gateway; connector still TCP
ZT=$(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
kubectl -n istio-system port-forward "pod/$ZT" 15000:15000 >/tmp/ztunnel-pf.log 2>&1 & ZTPF=$!
trap 'kill "$ZTPF" 2>/dev/null || true; rm -f /tmp/ztunnel-pf.log' EXIT
sleep 2
curl -fsS http://127.0.0.1:15000/config_dump | jq -r '.workloads[] | select(.name|test("otel-agent-(gateway|trace-connector)")) | [.name,.serviceAccount,.protocol] | @tsv' | sort
kill "$ZTPF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/ztunnel-pf.log
kubectl -n monitoring port-forward pod/prometheus-prom-kp-prometheus-0 19090:9090 >/tmp/prom-pf.log 2>&1 & PF=$!
trap 'kill "$PF" 2>/dev/null || true; rm -f /tmp/prom-pf.log' EXIT
sleep 1
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=up{pod=~"otel-agent-gateway.*"}' | jq -r '.data.result[] | [.metric.pod,.metric.job,.value[1]] | @tsv'
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=ALERTS{alertname="IstioPodNotCaptured"}' | jq '.data.result | length'
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=otelcol_loadbalancer_num_backends{job="otel-agent-gateway"}' | jq -r '.data.result[] | [.metric.pod,.value[1]] | @tsv'
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=(sum(rate(otelcol_receiver_refused_spans{job="otel-agent-gateway"}[5m])) or vector(0)) + (sum(rate(otelcol_receiver_refused_log_records{job="otel-agent-gateway"}[5m])) or vector(0)) + (sum(rate(otelcol_receiver_refused_metric_points{job="otel-agent-gateway"}[5m])) or vector(0))' | jq -e '(.status=="success") and (.data.result|length)>0 and all(.data.result[]; (.value[1]|tonumber)==0)' >/dev/null
kill "$PF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/prom-pf.log
# Direct hostname TLS/HTTP2 reachability (read-only; HTTP/2 415 is the gRPC endpoint rejecting an empty content-type, no record ingested).
code=$(timeout 8 curl -k --http2 -sS -o /dev/null -w '%{http_code}' https://agents-otel.k8s.somemissing.info:4317/ || true)
[ "$code" = 415 ] || { echo "gateway direct endpoint unexpected HTTP $code"; false; }
kubectl -n monitoring logs deploy/otel-agent-gateway --since=10m | grep -Ei 'error|failed|refused' | tail -40 || true
kubectl -n monitoring logs deploy/otel-agent-trace-connector --since=10m | grep -Ei 'error|failed|refused' | tail -40 || true
```

Expected: both gateway pods ambient, redirection, SA `otel-agent-gateway`, automount true; ztunnel gateway HBONE, connector still TCP; gateway `up == 1`; `IstioPodNotCaptured` 0; `otelcol_loadbalancer_num_backends >= 2` per gateway pod (or to connector readiness); receiver refused counters zero; direct hostname `https://agents-otel.k8s.somemissing.info:4317/` returns HTTP/2 415 from gRPC (endpoint/TLS reachable, no data sent); no errors. Real external OTLP ingestion is verified from gateway receiver/exporter metrics and ztunnel allowed logs when agent traffic is present; if traffic is idle, record it as idle/untested rather than claiming end-to-end ingestion verified. Roll back only if ingress/export breaks.

- [x] **Step 5: Rollback.**

Revert PR; gateway Deployment rolls unmeshed; `otel-agent-gateway-allow` remains inert; connector stays unmeshed and accepts plaintext `4317`. Verify gateway readiness, target up, no agent errors.

**Completion gate:** PR merged; gateway captured; open 4317/4318 and metrics 8888 verified; connector unmeshed; capture alert quiet.

---

### Task 11: Capture `otel-agent-trace-connector`

**Files:**
- Modify: `otel-agent-trace-connector.yaml` (add ambient label to Deployment template only; NP allowances were pre-staged in Task 9)

**Interfaces:**
- Consumes: Task 9 connector SA/automount false, connector AP/router AP connector principal, connector NP pre-staged gateway/Prometheus `15008` + link-local `13133`, and router NP outer `15008` from connector pods; Task 10 gateway captured; existing connector NP inner rules (`gateway -> 4317`, `monitoring ns -> 8888`); router NP monitoring Prometheus `15008` from Task 3.
- Produces: connector pods ambient HBONE via a label-only capture; connector NP allowances and router NP connector `15008` were pre-staged and remain through rollback until all pods unmesh; retirement deletes the NP.

- [x] **Step 1: Branch/preconditions.**

```bash
git fetch origin
git worktree add .worktrees/istio-otel-connector-capture -b feat/istio-otel-connector-capture origin/main
cd .worktrees/istio-otel-connector-capture
kubectl config current-context
kubectl -n monitoring get pods -l app=otel-agent-gateway -o json | jq -r '.items[] | [.metadata.name,.metadata.labels["istio.io/dataplane-mode"],(.metadata.annotations["ambient.istio.io/redirection"]//"missing")] | @tsv'
kubectl -n monitoring get pods -l app=otel-agent-trace-connector -o json | jq -r '.items[] | [.metadata.name,.spec.serviceAccountName,(.spec.automountServiceAccountToken|tostring),(.metadata.labels["istio.io/dataplane-mode"]//"-")] | @tsv'
kubectl -n monitoring get networkpolicy otel-agent-trace-connector -o yaml
```

Expected: Task 10 confirmed; gateway ambient; connector unmeshed SA `otel-agent-trace-connector` automount false; existing connector NP already has the Task 9 `15008`/`13133` rules; router NP already has connector `15008` from Task 9. Stop if not.

- [x] **Step 2: Add connector ambient label.**

In `otel-agent-trace-connector.yaml` under Deployment `spec.template.metadata.labels` add `istio.io/dataplane-mode: ambient`. Do not change the NetworkPolicy; its `15008`/`13133` rules were pre-staged in Task 9 so rollback is label-only.

- [x] **Step 3: Assert, validate, commit, open PR.**

```bash
yq 'select(.kind=="Deployment" and .metadata.name=="otel-agent-trace-connector") | .spec.template.metadata.labels["istio.io/dataplane-mode"]' otel-agent-trace-connector.yaml
yq 'select(.kind=="NetworkPolicy" and .metadata.name=="otel-agent-trace-connector") | [.spec.ingress[].ports[]?.port] | @json' otel-agent-trace-connector.yaml
git add otel-agent-trace-connector.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "feat(istio): capture otel-agent-trace-connector in ambient mode"
git push -u origin feat/istio-otel-connector-capture
gh pr create --base main --head feat/istio-otel-connector-capture \
  --title "feat(istio): capture otel-agent-trace-connector in ambient mode" \
  --body "Captures the OTel trace connector with its pre-staged SA/ALLOW policy, pre-staged connector NetworkPolicy 15008/13133 rules, and pre-staged router NetworkPolicy 15008 rule. This capture is label-only. Keeps inner/IP fallbacks until retirement. Spec: docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers-design.md"
```

Expected: assertions show ambient label; connector NP retains pre-staged 15008/13133 plus existing 4317/8888; router NP already has connector 15008 from Task 9; validators pass. Schedule this second connector roll during low activity (it flushes active turns/splits traces as the ring changes); record expected shutdown/split behavior. Wait for ArgoCD `vmubtkube-a` sync and connector rollout (`maxSurge:0`, one at a time).

- [x] **Step 4: Post-merge verification.**

```bash
kubectl -n monitoring rollout status deploy/otel-agent-trace-connector --timeout=15m
kubectl -n monitoring get pods -l app=otel-agent-trace-connector -o json | jq -r '.items[] | [.metadata.name,.spec.serviceAccountName,(.spec.automountServiceAccountToken|tostring),.metadata.labels["istio.io/dataplane-mode"],(.metadata.annotations["ambient.istio.io/redirection"]//"missing"),([.status.containerStatuses[]?.ready]|join(","))] | @tsv'
# Filtered ztunnel: both connector pods HBONE with new SA
ZT=$(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
kubectl -n istio-system port-forward "pod/$ZT" 15000:15000 >/tmp/ztunnel-pf.log 2>&1 & ZTPF=$!
trap 'kill "$ZTPF" 2>/dev/null || true; rm -f /tmp/ztunnel-pf.log' EXIT
sleep 2
curl -fsS http://127.0.0.1:15000/config_dump | jq -r '.workloads[] | select(.name|test("otel-agent-trace-connector")) | [.name,.serviceAccount,.protocol] | @tsv' | sort
kill "$ZTPF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/ztunnel-pf.log
kubectl -n monitoring port-forward pod/prometheus-prom-kp-prometheus-0 19090:9090 >/tmp/prom-pf.log 2>&1 & PF=$!
trap 'kill "$PF" 2>/dev/null || true; rm -f /tmp/prom-pf.log' EXIT
sleep 1
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=up{pod=~"otel-agent-(gateway|trace-connector).*"}' | jq -r '.data.result[] | [.metric.pod,.metric.job,.value[1]] | @tsv'
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=otelcol_loadbalancer_num_backends{job="otel-agent-gateway"}' | jq -r '.data.result[] | [.metric.pod,.value[1]] | @tsv'
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=ALERTS{alertname="IstioPodNotCaptured"}' | jq '.data.result | length'
# Connector remote-write health (local PodMonitor metrics; nonempty per replica, no 5m failures).
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=otelcol_exporter_sent_metric_points{job="otel-agent-trace-connector",exporter="prometheus_remote_write"}' | jq -e '(.status=="success") and (.data.result|length)>=2' >/dev/null
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=(sum(rate(otelcol_exporter_send_failed_metric_points{job="otel-agent-trace-connector"}[5m])) or vector(0)) + (sum(rate(otelcol_exporter_prometheusremotewrite_failed_translations{job="otel-agent-trace-connector"}[5m])) or vector(0)) + (sum(rate(otelcol_exporter_enqueue_failed_metric_points{job="otel-agent-trace-connector"}[5m])) or vector(0))' | jq -e '(.status=="success") and (.data.result|length)>0 and all(.data.result[]; (.value[1]|tonumber)==0)' >/dev/null
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=ALERTS{alertname=~"AgentTraceConnectorMetrics.*"}' | jq -e '.data.result | length == 0'
kill "$PF" 2>/dev/null || true; wait "$PF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/prom-pf.log
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=10m --tail=3000 \
  | grep -E 'sa/otel-agent-trace-connector|allow policies exist, but none allowed' | tail -80
kubectl -n thanos port-forward svc/thanos-query 19095:9090 >/tmp/tq-pf.log 2>&1 & TQ=$!
trap 'kill "$TQ" 2>/dev/null || true; rm -f /tmp/tq-pf.log' EXIT
sleep 1
# Connector-produced series in Thanos (when agent traffic exists; otherwise mark idle/untested).
curl -fsSG http://127.0.0.1:19095/api/v1/query --data-urlencode 'query=count by (collector_replica) (target_info{job=~".*claude.*|.*codex.*"})' --data-urlencode 'dedup=false' | jq -c '{status,n:(.data.result|length),replicas:[.data.result[].metric.collector_replica],warnings:(.warnings//[])}'
kill "$TQ" 2>/dev/null || true; trap - EXIT; rm -f /tmp/tq-pf.log
kubectl -n monitoring logs deploy/otel-agent-trace-connector --since=10m | grep -Ei 'error|failed|refused|denied' | tail -40 || true
kubectl -n monitoring logs deploy/otel-agent-gateway --since=10m | grep -Ei 'error|failed|refused|denied' | tail -40 || true
```

Expected: both connector pods ambient, redirection, SA `otel-agent-trace-connector`, automount false, Ready (probes pass with pre-staged link-local rule); gateway and connector ztunnel HBONE; all OTel scrape targets `up == 1`; gateway `otelcol_loadbalancer_num_backends >=2`; `IstioPodNotCaptured` 0; ztunnel logs show connector allowed to router `19291` HBONE with connector principal and gateway→connector allowed; no production denies/errors; connector exporter sent-metric series present for both replicas, zero 5m metric-export/translation/enqueue failure rate, and `AgentTraceConnectorMetrics*` alerts empty; Thanos connector-produced series `collector_replica` entries reflect new pods when traffic exists, otherwise record idle/untested; verify ordinary trace continuity after the roll (record expected shutdown/split behavior). Run the ztunnel capacity check recipe and record results; stop if thresholds are exceeded. If connector probes fail or gateway has no backends, stop.

- [x] **Step 5: Rollback.**

Revert PR: removes only the ambient label and rolls connector unmeshed; the pre-staged connector NP allowances (`15008`/`13133`) and router NP connector `15008` from Task 9 remain in place through the rollout, so old captured pods keep HBONE/probe access until replaced. Existing connector NP inner `4317` from gateway and monitoring `8888` remain; gateway (captured) calls unmeshed connector plaintext and router `ipBlock 19291` admits connector remote write. Verify all old connector pods gone/Ready, targets, gateway backend count, router tenant; keep Task 9 policies/SA until unmeshed. The pre-staged allowances are removed only by Task 16 after all captures or a later explicit cleanup once all connector pods are unmeshed.

**Completion gate:** PR merged; connector captured with new SA; probes and HBONE flows verified; pre-staged NP allowances retained; ztunnel capacity recorded; trace continuity checked; capture alert quiet; NP kept for Task 16 deletion.

---

### Task 12: Capture the central `monitoring/otel-collector`

**Files:** Modify `application.otel-collector.yaml` (add `podLabels: {istio.io/dataplane-mode: ambient}` under `spec.source.helm.valuesObject`).

**Interfaces:** Consumes Task 9 `otel-collector-allow` (namespace monitoring selector name/instance); central chart SA/automount on; Prometheus captured; no NetworkPolicy on central collector. Produces central collector ambient; design rule 2 open `4317/4318/5140`, principal `prom-kp-prometheus -> 8888`; outbound to unmeshed HyperDX passthrough.

- [x] **Step 1: Branch/preconditions.**

```bash
git fetch origin
git worktree add .worktrees/istio-otel-collector-capture -b feat/istio-otel-collector-capture origin/main
cd .worktrees/istio-otel-collector-capture
kubectl config current-context
kubectl -n monitoring get deploy -l app.kubernetes.io/name=opentelemetry-collector -o json | jq -r '.items[] | [.metadata.name,.spec.template.spec.serviceAccountName,(.spec.template.spec.automountServiceAccountToken|tostring)] | @tsv'
kubectl -n monitoring get authorizationpolicy otel-collector-allow -o yaml
```

Expected: Task 11 verified; central Deployment unmeshed, SA `otel-collector-opentelemetry-collector`, automount true; AP live.

- [x] **Step 2: Add chart podLabels.**

In `application.otel-collector.yaml` under `spec.source.helm.valuesObject` (alongside `mode`, `image`, `config`, etc.) add:

```yaml
        podLabels:
          istio.io/dataplane-mode: ambient
```

Keep automount/SA/probes/config/Service unchanged. Verify the chart renders `podLabels` into the Deployment pod template (`helm template` or local chart cache).

- [x] **Step 3: Assert, validate, commit, open PR.**

```bash
yq '.spec.source.helm.valuesObject.podLabels["istio.io/dataplane-mode"]' application.otel-collector.yaml
git add application.otel-collector.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
sh .ci/validate-helm.sh
git commit -m "feat(istio): capture central OTel collector in ambient mode"
git push -u origin feat/istio-otel-collector-capture
gh pr create --base main --head feat/istio-otel-collector-capture \
  --title "feat(istio): capture central OTel collector in ambient mode" \
  --body "Adds chart podLabels ambient to the central monitoring OTel collector. Design rule 2 open 4317/4318/5140 preserves OTLP/syslog ingest from captured and unmeshed/LAN clients; 8888 is Prometheus-only. No NetworkPolicy exists. Spec: docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers-design.md"
```

Expected: validators pass; wait for ArgoCD `otel-collector` sync and Deployment rollout.

- [x] **Step 4: Post-merge verification.**

```bash
kubectl -n monitoring rollout status deploy/otel-collector-opentelemetry-collector --timeout=10m
kubectl -n monitoring get pod -l app.kubernetes.io/name=opentelemetry-collector,app.kubernetes.io/instance=otel-collector -o json | jq -r '.items[] | [.metadata.name,.spec.serviceAccountName,(.spec.automountServiceAccountToken|tostring),.metadata.labels["istio.io/dataplane-mode"],(.metadata.annotations["ambient.istio.io/redirection"]//"missing")] | @tsv'
kubectl -n monitoring get svc otel-collector-opentelemetry-collector -o json | jq -r '.spec.ports[] | "\(.name):\(.port)->\(.targetPort)/\(.protocol)"'
# Filtered ztunnel: central collector HBONE
ZT=$(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
kubectl -n istio-system port-forward "pod/$ZT" 15000:15000 >/tmp/ztunnel-pf.log 2>&1 & ZTPF=$!
trap 'kill "$ZTPF" 2>/dev/null || true; rm -f /tmp/ztunnel-pf.log' EXIT
sleep 2
curl -fsS http://127.0.0.1:15000/config_dump | jq -r '.workloads[] | select(.namespace=="monitoring" and .serviceAccount=="otel-collector-opentelemetry-collector") | [.name,.serviceAccount,.protocol] | @tsv'
kill "$ZTPF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/ztunnel-pf.log
# Direct LAN OTLP gRPC endpoint (read-only HTTP/2 415 from gRPC; no record sent) and syslog TCP connect.
code=$(timeout 8 curl -k --http2 -sS -o /dev/null -w '%{http_code}' https://otel-collector.k8s.somemissing.info:4317/ || true)
[ "$code" = 415 ] || { echo "central OTLP direct endpoint unexpected HTTP $code"; false; }
timeout 8 bash -c 'exec 3<>/dev/tcp/syslog.k8s.somemissing.info/514' || { echo "syslog TCP connect failed"; false; }
kubectl -n monitoring port-forward pod/prometheus-prom-kp-prometheus-0 19090:9090 >/tmp/prom-pf.log 2>&1 & PF=$!
trap 'kill "$PF" 2>/dev/null || true; rm -f /tmp/prom-pf.log' EXIT
sleep 1
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=up{namespace="monitoring",job=~".*otel-collector.*"}' | jq -r '.data.result[] | [.metric.pod,.value[1]] | @tsv'
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=ALERTS{alertname="IstioPodNotCaptured"}' | jq '.data.result | length'
# Central collector receiver/exporter counters (existing traffic must continue)
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=sum(rate(otelcol_receiver_accepted_log_records{job="otel-collector-opentelemetry-collector"}[5m]))' | jq -c '.data.result[0]'
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=sum(rate(otelcol_exporter_sent_log_records{job="otel-collector-opentelemetry-collector"}[5m]))' | jq -c '.data.result[0]'
kill "$PF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/prom-pf.log
kubectl -n monitoring logs deploy/otel-collector-opentelemetry-collector --since=10m | grep -Ei 'error|failed|refused|denied' | tail -50 || true
kubectl -n monitoring logs deploy/otel-collector-opentelemetry-collector --since=10m | grep -Ei 'syslog|5140|started' | tail -20 || true
```

Expected: central pod ambient/redirection, SA `otel-collector-opentelemetry-collector`, automount true; ztunnel HBONE; ServiceMonitor target `up == 1`; `IstioPodNotCaptured` 0; receiver/exporter accepted/sent rates not zero and no errors; direct `https://otel-collector.k8s.somemissing.info:4317/` returns HTTP/2 415 from gRPC and TCP connect to `syslog.k8s.somemissing.info:514` succeeds (connect only; no payload); existing syslog UDP/TCP and OTLP ingest (Envoy/authz/Thanos/ArgoCD/fluent-bit/Grafana/Prometheus) continue (verify metrics/logs; optionally a human-approved TCP syslog payload probe—never print credentials). Check collector logs for `k8s_attributes`/Kubernetes API errors and spot-check that a meshed sender's log record retains pod metadata in HyperDX if available. Check collector logs for TCP syslog `5140` receivers; if any TCP senders exist, require at least one allowed `5140` flow/record (UDP is outside ztunnel). Mark idle flows as idle/untested rather than verified. Run the ztunnel capacity check recipe and record results. If ingest/exports break, roll back.

- [x] **Step 5: Rollback.**

Revert PR; remove chart `podLabels` -> Deployment rolls unmeshed (with `maxUnavailable:0`/overlap); `otel-collector-allow` inert; all existing OTLP/syslog traffic works plaintext. Verify ServiceMonitor target and ingest counters recover.

**Completion gate:** PR merged; central collector ambient; ServiceMonitor/traffic/export counters verified; capture alert quiet.

---

### Task 13: Capture `projectcontour/otel-collector`

**Files:** Modify `application.otel-collector-contour.yaml` (add `podLabels: {istio.io/dataplane-mode: ambient}` under `spec.source.helm.valuesObject`).

**Interfaces:** Consumes Task 9 `projectcontour/otel-collector-allow`; Envoy/authz already captured; Prometheus captured; chart SA `otel-collector` automount off from Task 9 (no Kubernetes API use); no NP. Produces projectcontour collector ambient; Envoy/authz principals on `4317`, `prom-kp` on `8888`; outbound to central collector works via design rule 2 open 4317/passthrough or HBONE.

- [x] **Step 1: Branch/preconditions.**

```bash
git fetch origin
git worktree add .worktrees/istio-otel-contour-capture -b feat/istio-otel-contour-capture origin/main
cd .worktrees/istio-otel-contour-capture
kubectl config current-context
kubectl -n projectcontour get deployment -l app.kubernetes.io/name=opentelemetry-collector -o json | jq -r '.items[] | [.metadata.name,.spec.template.spec.serviceAccountName,(.spec.template.spec.automountServiceAccountToken|tostring)] | @tsv'
kubectl -n projectcontour get pods -l app.kubernetes.io/name=opentelemetry-collector -o json | jq -r '.items[] | [.metadata.name,.metadata.labels["istio.io/dataplane-mode"]//"-"] | @tsv'
kubectl -n projectcontour get authorizationpolicy otel-collector-allow -o yaml
```

Expected: Task 12 verified; projectcontour collector unmeshed SA `otel-collector` automount false; AP live; Envoy/authz ambient.

- [x] **Step 2: Add chart podLabels.**

In `application.otel-collector-contour.yaml` under `spec.source.helm.valuesObject` add:

```yaml
        podLabels:
          istio.io/dataplane-mode: ambient
```

Keep `fullnameOverride`, serviceAccount automount false, mode, config, resources, ServiceMonitor, and rollout unchanged.

- [x] **Step 3: Assert, validate, commit, open PR.**

```bash
yq '.spec.source.helm.valuesObject.podLabels["istio.io/dataplane-mode"]' application.otel-collector-contour.yaml
git add application.otel-collector-contour.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
sh .ci/validate-helm.sh
git commit -m "feat(istio): capture projectcontour OTel collector in ambient mode"
git push -u origin feat/istio-otel-contour-capture
gh pr create --base main --head feat/istio-otel-contour-capture \
  --title "feat(istio): capture projectcontour OTel collector in ambient mode" \
  --body "Adds chart podLabels ambient to projectcontour/otel-collector. The pre-staged ALLOW policy admits Envoy/authz on 4317 and Prometheus on 8888; no NetworkPolicy exists. Spec: docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers-design.md"
```

Expected: validators pass; wait for ArgoCD `otel-collector-contour` sync and Deployment rollout.

- [x] **Step 4: Post-merge verification.**

```bash
kubectl -n projectcontour rollout status deploy -l app.kubernetes.io/name=opentelemetry-collector --timeout=10m
kubectl -n projectcontour get pods -l app.kubernetes.io/name=opentelemetry-collector -o json | jq -r '.items[] | [.metadata.name,.spec.serviceAccountName,(.spec.automountServiceAccountToken|tostring),.metadata.labels["istio.io/dataplane-mode"],(.metadata.annotations["ambient.istio.io/redirection"]//"missing")] | @tsv'
kubectl -n monitoring port-forward pod/prometheus-prom-kp-prometheus-0 19090:9090 >/tmp/prom-pf.log 2>&1 & PF=$!
trap 'kill "$PF" 2>/dev/null || true; rm -f /tmp/prom-pf.log' EXIT
sleep 1
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=up{namespace="projectcontour",job=~".*otel-collector.*"}' | jq -r '.data.result[] | [.metric.pod,.metric.instance,.value[1]] | @tsv'
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=ALERTS{alertname="IstioPodNotCaptured"}' | jq '.data.result | length'
kill "$PF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/prom-pf.log
kubectl -n projectcontour logs deploy/otel-collector --since=10m | grep -Ei 'error|failed|refused|denied' | tail -40 || true
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=10m --tail=3000 \
  | grep -E 'projectcontour/sa/(envoy|python-envoy-authz)|allow policies exist, but none allowed' | tail -60
```

Expected: projectcontour collector pod ambient/redirection, SA `otel-collector`, automount false; ServiceMonitor `up == 1`; `IstioPodNotCaptured` 0; Envoy/authz traces still accepted (check collector logs/metrics for OTLP receiver spans and no export errors); ztunnel logs show allowed HBONE from Envoy/authz on `4317` when traffic exists; central collector export continues; mark idle trace flows as idle/untested rather than verified. If Envoy/authz trace flow fails, roll back.

- [x] **Step 5: Rollback.**

Revert PR; remove chart `podLabels`; Deployment rolls unmeshed; AP inert; Envoy/authz (captured) send plaintext to unmeshed projectcontour collector (no NP), central collector still accepts projectcontour collector's outbound. Verify target up and tracing.

**Completion gate:** PR merged; projectcontour collector captured; scrape/tracing/ztunnel checks pass; capture alert quiet.

---

### Task 14: Capture the `monitoring/otel-logs` DaemonSet

**Files:** Modify `application.otel-logs-daemonset.yaml` (add `podLabels: {istio.io/dataplane-mode: ambient}` under `spec.source.helm.valuesObject`).

**Interfaces:** Consumes Task 9 `otel-logs-allow` (principal `prom-kp-prometheus` → `8888`); logs chart SA `otel-logs-opentelemetry-collector` automount on; no NP; outbound to unmeshed HyperDX passthrough. Produces all 8 DaemonSet pods ambient; 8 PodMonitor targets up; log export continues.

- [x] **Step 1: Branch/preconditions.**

```bash
git fetch origin
git worktree add .worktrees/istio-otel-logs-capture -b feat/istio-otel-logs-capture origin/main
cd .worktrees/istio-otel-logs-capture
kubectl config current-context
kubectl -n monitoring get daemonset -l app.kubernetes.io/name=opentelemetry-collector -o json | jq -r '.items[] | [.metadata.name,.spec.template.spec.serviceAccountName,(.spec.template.spec.automountServiceAccountToken|tostring)] | @tsv'
kubectl -n monitoring get pods -l app.kubernetes.io/name=opentelemetry-collector,app.kubernetes.io/instance=otel-logs -o json | jq -r '.items[] | [.metadata.name,.metadata.labels["istio.io/dataplane-mode"]//"-"] | @tsv'
kubectl -n monitoring get authorizationpolicy otel-logs-allow -o yaml
```

Expected: Task 13 verified; logs DaemonSet unmeshed, SA `otel-logs-opentelemetry-collector`, automount true; AP live.

- [x] **Step 2: Add chart podLabels.**

In `application.otel-logs-daemonset.yaml` under `spec.source.helm.valuesObject` add:

```yaml
        podLabels:
          istio.io/dataplane-mode: ambient
```

Keep `mode`, `presets`, `config`, `securityContext`, hostPath, tolerations, PodMonitor unchanged.

- [x] **Step 3: Assert, validate, commit, open PR.**

```bash
yq '.spec.source.helm.valuesObject.podLabels["istio.io/dataplane-mode"]' application.otel-logs-daemonset.yaml
git add application.otel-logs-daemonset.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
sh .ci/validate-helm.sh
git commit -m "feat(istio): capture otel-logs DaemonSet in ambient mode"
git push -u origin feat/istio-otel-logs-capture
gh pr create --base main --head feat/istio-otel-logs-capture \
  --title "feat(istio): capture otel-logs DaemonSet in ambient mode" \
  --body "Adds chart podLabels ambient to the monitoring otel-logs DaemonSet. Prometheus scrape on 8888 uses the pre-staged principal; outbound to HyperDX remains passthrough until Phase 3; no NetworkPolicy exists. Spec: docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers-design.md"
```

Expected: validators pass; wait for ArgoCD `otel-logs-daemonset` sync and DaemonSet rollout.

- [x] **Step 4: Post-merge verification.**

```bash
kubectl -n monitoring rollout status daemonset/otel-logs-opentelemetry-collector-agent --timeout=15m
kubectl -n monitoring get pods -l app.kubernetes.io/name=opentelemetry-collector,app.kubernetes.io/instance=otel-logs -o json | jq -r '.items[] | [.metadata.name,.spec.serviceAccountName,(.spec.automountServiceAccountToken|tostring),.metadata.labels["istio.io/dataplane-mode"],(.metadata.annotations["ambient.istio.io/redirection"]//"missing"),([.status.containerStatuses[]?.ready]|join(","))] | @tsv'
kubectl -n monitoring port-forward pod/prometheus-prom-kp-prometheus-0 19090:9090 >/tmp/prom-pf.log 2>&1 & PF=$!
trap 'kill "$PF" 2>/dev/null || true; rm -f /tmp/prom-pf.log' EXIT
sleep 1
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=up{job=~".*otel-logs.*"}' | jq -r '.data.result[] | [.metric.pod,.value[1]] | @tsv'
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=count(up{job=~".*otel-logs.*"} == 1)' | jq -r '.data.result[0].value[1]'
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=ALERTS{alertname="IstioPodNotCaptured"}' | jq '.data.result | length'
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=sum(rate(otelcol_exporter_sent_log_records{job=~".*otel-logs.*"}[5m]))' | jq -c '.data.result[0]'
kill "$PF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/prom-pf.log
kubectl -n monitoring logs -l app.kubernetes.io/name=opentelemetry-collector,app.kubernetes.io/instance=otel-logs --tail=100 --all-containers=true | grep -Ei 'error|failed|denied' | tail -40 || true
```

Expected: all live DaemonSet pods ambient/redirection, SA `otel-logs-opentelemetry-collector`, automount true, Ready; PodMonitor `up == 1` for every pod and count equals live node/pod count (audit baseline 8); `IstioPodNotCaptured` 0; exporter sent log records rate >0/no errors; no deny logs. Run the ztunnel capacity check recipe and record results; stop if thresholds are exceeded. If pods lose readiness or export stops, roll back.

- [x] **Step 5: Rollback.**

Revert PR; remove chart `podLabels`; DaemonSet rolls unmeshed; AP inert; log export plaintext to HyperDX. Verify target count, readiness, exporter rate.

**Completion gate:** PR merged; all logs pods ambient/Ready; PodMonitor 8/8 (or live node count) up; export metrics/no errors; ztunnel capacity recorded; capture alert quiet.

---

### Task 15: Capture Alertmanager

**Files:** Modify `application.kube-prometheus.yaml` (add `alertmanager.alertmanagerSpec.podMetadata.labels["istio.io/dataplane-mode"]: ambient`; do **not** use `alertmanager.podLabels`).

**Interfaces:** Consumes Task 7 `alertmanager-allow` (both Prom SAs and Grafana → 9093, kp → 8080); Alertmanager statefulset single replica SA `prom-kp-alertmanager` automount false; both Prometheus and Grafana captured; no NP. Produces Alertmanager ambient; principals active, including Grafana's existing Alertmanager datasource; no 9094 rule.

- [x] **Step 1: Branch/preconditions.**

```bash
git fetch origin
git worktree add .worktrees/istio-alertmanager-capture -b feat/istio-alertmanager-capture origin/main
cd .worktrees/istio-alertmanager-capture
kubectl config current-context
kubectl -n monitoring get sts alertmanager-prom-kp-alertmanager -o json | jq -r '.spec.template.spec | [.serviceAccountName,(.automountServiceAccountToken|tostring)] | @tsv'
kubectl -n monitoring get pods -l app.kubernetes.io/name=alertmanager -o json | jq -r '.items[] | [.metadata.name,.spec.serviceAccountName,(.spec.automountServiceAccountToken|tostring),(.metadata.labels["istio.io/dataplane-mode"]//"-")] | @tsv'
kubectl -n monitoring get authorizationpolicy alertmanager-allow -o yaml
test -n "$(kubectl -n monitoring get pods -l app.kubernetes.io/name=alertmanager,app.kubernetes.io/instance=prom-kp-alertmanager -o name)" || { echo "alertmanager AP selector labels missing on live pod"; false; }
kubectl -n monitoring get configmap prom-kp-grafana-datasource -o json | jq -r '.data["datasource.yaml"]' | grep -A3 'type: alertmanager'
```

Expected: Task 14 verified; Alertmanager unmeshed SA `prom-kp-alertmanager` automount false and live AP selector labels `app.kubernetes.io/name=alertmanager,app.kubernetes.io/instance=prom-kp-alertmanager`; AP live; both Prometheus pods ambient; live `prom-kp-grafana-datasource` ConfigMap still contains the Alertmanager datasource (stop and revise the spec/plan if absent).

- [x] **Step 2: Add `alertmanagerSpec.podMetadata` label.**

In `application.kube-prometheus.yaml`, under `spec.source.helm.valuesObject.alertmanager` add (preserving `secret.annotations`):

```yaml
          alertmanagerSpec:
            podMetadata:
              labels:
                istio.io/dataplane-mode: ambient
```

Do not add `podLabels` under `alertmanager` (that chart key belongs to the upgrade-crd job). Do not change replicas, receivers, SA, or Service.

- [x] **Step 3: Assert, validate, commit, open PR.**

```bash
yq '.spec.source.helm.valuesObject.alertmanager.alertmanagerSpec.podMetadata.labels["istio.io/dataplane-mode"]' application.kube-prometheus.yaml
test -z "$(yq '.spec.source.helm.valuesObject.alertmanager.podLabels // ""' application.kube-prometheus.yaml)"
git add application.kube-prometheus.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
sh .ci/validate-helm.sh
git commit -m "feat(istio): capture Alertmanager in ambient mode"
git push -u origin feat/istio-alertmanager-capture
gh pr create --base main --head feat/istio-alertmanager-capture \
  --title "feat(istio): capture Alertmanager in ambient mode" \
  --body "Adds alertmanager.alertmanagerSpec.podMetadata.labels ambient. Pre-staged ALLOW policy admits both Prometheus instances and Grafana's Alertmanager datasource on 9093 and kp reloader scrape on 8080; no NetworkPolicy exists; 9094 gossip remains unallowed for the single replica. Spec: docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers-design.md"
```

Expected: assertions pass; validators pass; wait for ArgoCD kube-prometheus sync and Alertmanager StatefulSet rollout.

- [x] **Step 4: Post-merge verification.**

```bash
kubectl -n monitoring rollout status statefulset/alertmanager-prom-kp-alertmanager --timeout=10m
kubectl -n monitoring get pod alertmanager-prom-kp-alertmanager-0 -o json | jq -r '[.metadata.name,.spec.serviceAccountName,(.spec.automountServiceAccountToken|tostring),.metadata.labels["istio.io/dataplane-mode"],(.metadata.annotations["ambient.istio.io/redirection"]//"missing")] | @tsv'
kubectl -n monitoring get configmap prom-kp-grafana-datasource -o json \
  | jq -r '.data["datasource.yaml"]' | grep -A3 'type: alertmanager'
kubectl -n monitoring get authorizationpolicy alertmanager-allow -o yaml | grep -F 'prom-grafana'
for pod in prometheus-prom-kp-prometheus-0 prometheus-prom-kp-prometheus-1 prometheus-ext-0 prometheus-ext-1; do
  port=19090; case "$pod" in *-1|*ext-*) port=19091;; esac
  # 19091 is reused sequentially; each port-forward is stopped before the next
  kubectl -n monitoring port-forward "pod/$pod" "$port:9090" >/tmp/prom-pf.log 2>&1 & PF=$!
  trap 'kill "$PF" 2>/dev/null || true; rm -f /tmp/prom-pf.log' EXIT
  sleep 1
  curl -fsS "http://127.0.0.1:$port/api/v1/alertmanagers" | jq -c --arg p "$pod" '{pod:$p,urls:[.data.activeAlertmanagers[].url]}'
  curl -fsSG "http://127.0.0.1:$port/api/v1/query" --data-urlencode 'query=ALERTS{alertname="IstioPodNotCaptured"}' | jq -c --arg p "$pod" '{pod:$p,alerts:(.data.result|length)}'
  kill "$PF" 2>/dev/null || true; wait "$PF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/prom-pf.log
done
kubectl -n monitoring port-forward pod/prometheus-prom-kp-prometheus-0 19090:9090 >/tmp/prom-pf.log 2>&1 & PF=$!
trap 'kill "$PF" 2>/dev/null || true; rm -f /tmp/prom-pf.log' EXIT
sleep 1
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=up{job=~".*prom-kp-alertmanager.*"}' | jq -r '.data.result[] | [.metric.pod,.metric.instance,.metric.instance_port,.value[1]] | @tsv'
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=sum(rate(prometheus_notifications_errors_total[5m]))' | jq -c '.data.result[0]'
kill "$PF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/prom-pf.log
kubectl -n monitoring port-forward svc/prom-kp-alertmanager 19093:9093 >/tmp/am-pf.log 2>&1 & AM=$!
trap 'kill "$AM" 2>/dev/null || true; rm -f /tmp/am-pf.log' EXIT
sleep 1
curl -fsS http://127.0.0.1:19093/-/ready
curl -fsS http://127.0.0.1:19093/api/v2/alerts | jq 'length'
kill "$AM" 2>/dev/null || true; trap - EXIT; rm -f /tmp/am-pf.log
# Filtered ztunnel: alertmanager HBONE SA prom-kp-alertmanager
ZT=$(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
kubectl -n istio-system port-forward "pod/$ZT" 15000:15000 >/tmp/ztunnel-pf.log 2>&1 & ZTPF=$!
trap 'kill "$ZTPF" 2>/dev/null || true; rm -f /tmp/ztunnel-pf.log' EXIT
sleep 2
curl -fsS http://127.0.0.1:15000/config_dump | jq -r '.workloads[] | select(.namespace=="monitoring" and .serviceAccount=="prom-kp-alertmanager") | [.name,.serviceAccount,.protocol] | @tsv'
kill "$ZTPF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/ztunnel-pf.log
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=10m --tail=3000 \
  | grep -E 'sa/(prom-kp-prometheus|prometheus-ext|prom-grafana).*(9093|8080)|allow policies exist, but none allowed' | tail -60
kubectl -n monitoring logs statefulset/alertmanager-prom-kp-alertmanager --since=10m --all-containers=true | grep -Ei 'error|failed|refused|denied' | tail -40 || true
```

Expected: Alertmanager pod ambient/redirection, SA `prom-kp-alertmanager`, automount false; ztunnel HBONE; all four Prometheus pods list the Alertmanager active URL and have no `IstioPodNotCaptured` alerts (within 5m); ServiceMonitor endpoints `9093` and `8080` `up == 1`; notification error rate 0; Alertmanager ready API returns OK and `/api/v2/alerts` is reachable (Watchdog or existing alerts present if any); ztunnel allowed logs show both Prometheus SAs to `9093` and kp to `8080`; no errors. Grafana-to-Alertmanager check: the ConfigMap still points the Alertmanager datasource at `prom-kp-alertmanager.monitoring:9093`, `prom-grafana` is present in `alertmanager-allow`, and after opening/refreshing Grafana's Alertmanager datasource or Alerting UI with an authenticated session (never print credentials), ztunnel logs show allowed `sa/prom-grafana` → `9093`; if no UI/API request occurs, record the config/policy check as **pending live UI verification** and perform the UI check when next used (do not mark the live flow verified). If Alertmanager ingest fails, roll back.

- [x] **Step 5: Rollback.**

Revert PR; remove `alertmanagerSpec.podMetadata.labels`; StatefulSet pod rolls unmeshed; AP stays inert; captured Prometheus sends plaintext alerts to unmeshed Alertmanager via passthrough. Verify active alertmanagers/ready/notifications and `up` targets.

**Completion gate:** PR merged; Alertmanager ambient; both Prometheus instances deliver; ServiceMonitor up; Grafana-to-Alertmanager config/policy verified (live UI fetch verified or explicitly recorded pending); capture alert quiet.

---

### Task 16: Retire Phase 1 PodCIDR rules and delete Phase 1 NetworkPolicies

**Files:**
- Modify: `istio-authorizationpolicy-cnpg-default.yaml` (remove both `ipBlocks` rules; keep principals; update header)
- Modify: `immich/istio-authorizationpolicies.yaml` (remove `ipBlocks` from `immich-postgres-allow` and `immich-server-allow`; keep principals; update header)
- Modify: `thanos/istio-authorizationpolicies.yaml` (remove all phase-1 `ipBlocks`; replace query `9090` with a from-less design rule 2 open rule; router `19291` becomes principal-only; keep principal rules)
- Modify: `thanos/thanos-receive-router-service.yaml` (remove the `external-dns.kubernetes.io/hostname` annotation and the `remote-write-http` port `80`)
- Delete: `thanos/networkpolicies.yaml` (all 7 Thanos NPs)
- Delete: `immich/networkpolicies.yaml` (both Immich NPs)
- Modify: `cluster.default.yaml` (delete `NetworkPolicy/cnpg-default` document and its transitional comment; keep all other resources)
- Modify: `otel-agent-trace-connector.yaml` (delete `NetworkPolicy/otel-agent-trace-connector` document and update comments)

**Interfaces:** Consumes all Tasks 1–15 verified; all Phase 1 callers ambient; Task 16 is the single retirement change after all captures. Produces zero `ipBlocks` in Istio APs, design rule 2 open rules for LAN ports, all 11 Phase 1 NPs deleted (10 transitional destination NPs plus the connector's own NP), no paired 15008 rules in those namespaces. The single PR is safe because within each ArgoCD Application the AuthorizationPolicy updates and NetworkPolicy deletions apply together (`PruneLast=true`). Reverting it restores the original PodCIDR rules and NPs, but not IP fallbacks for Phase 1-new destinations; see Step 6 rollback dependency handling.

- [x] **Step 1: Branch and verify all captures complete.**

```bash
git fetch origin
git worktree add .worktrees/istio-phase1-retire -b feat/istio-phase1-retire origin/main
cd .worktrees/istio-phase1-retire
kubectl config current-context
kubectl get pods -A -l istio.io/dataplane-mode=ambient -o json | jq -r '.items[] | [.metadata.namespace,.metadata.name,.status.phase,.spec.serviceAccountName,(.metadata.annotations["ambient.istio.io/redirection"]//"missing")] | @tsv' | sort
kubectl get authorizationpolicy -A -o json | jq -r '.items[] | [.metadata.namespace,.metadata.name,([.status.conditions[]?|select(.type=="ZtunnelAccepted")|.status]|join(","))] | @tsv' | sort
kubectl get networkpolicy -A -o name | sort
```

Expected: Tasks 1–15 merged/verified; every expected caller pod ambient with redirection enabled and no `allowedSourcePrefixes`; all APs accepted (allow-nothing plus 30 others; verify live list); live NPs match the 11 Phase 1 NPs plus unrelated namespace NPs. Run the Common verification recipes independent inventory/KSM UID block before continuing: every expected pod must match the controller/CNPG inventory and appear in both deduplicated KSM label and annotation sets on both kp Prometheus replicas; run the per-replica target/remote-write checks and Thanos `dedup=false` writer checks. If any capture is incomplete, stop—do not retire.

- [x] **Step 2: Remove PodCIDR rules and replace LAN ports with design rule 2 open rules.**

In `istio-authorizationpolicy-cnpg-default.yaml`: delete both `ipBlocks` rules (`8000`, `9187`); keep `vikunja`, `cnpg-default`, principal `cnpg-manager` → `8000`, and principal `prom-kp-prometheus` → `9187`. Update comments.

In `immich/istio-authorizationpolicies.yaml`: in `immich-postgres-allow`, delete both `ipBlocks` rules (`8000` and `9187`) keeping server/self/operator/prom-kp principals; in `immich-server-allow`, delete the `ipBlocks` rule (`8081`,`8082`) keeping Envoy + prom-kp principals. Update header/comment lines that mention PodCIDR.

In `thanos/istio-authorizationpolicies.yaml`:
- `thanos-query-allow`: delete the `ipBlocks` rule; add design rule 2 open rule (keep principal kp/grafana rules):

```yaml
    - to:
        - operation:
            ports:
              - "9090"
```

- `thanos-receive-router-allow`: delete both `ipBlocks` rules (`19291`, `10902`); keep the ext/kp/connector principals on `19291` and the kp principal on `10902`. Do **not** add an open `19291` rule: the only external writer, the `docker01` Prometheus, was retired on 2026-12-23. Before the change, confirm that no unmeshed client still writes: every established `19291` connection on the router pods must come from a captured `prom-kp-prometheus`, `prometheus-ext` or `otel-agent-trace-connector` pod IP. If another client appears, stop.
- `thanos/thanos-receive-router-service.yaml`: remove the `external-dns.kubernetes.io/hostname: prom-remote-write.k8s.somemissing.info` annotation and the `remote-write-http` port `80`. In-cluster writers use the Service name on `19291`.

- `thanos-store-allow`, `thanos-compact-allow`, `thanos-receive-controller-allow`, `thanos-receive-ingestor-default-allow`, both memcached policies: delete their `ipBlocks` rules; keep all principal rules. Update comments to describe design rule 2 LAN and principal-only metrics.

- [x] **Step 3: Delete the 11 Phase 1 NetworkPolicies.**

- Delete the entire `thanos/networkpolicies.yaml` file (`thanos-receive-router`, `thanos-store`, `thanos-compact`, `thanos-receive-controller`, `thanos-receive-ingestor-default`, `thanos-caching-bucket-memcached`, `thanos-index-cache-memcached`).
- Delete the entire `immich/networkpolicies.yaml` file (`immich-server`, `immich-postgres`).
- In `cluster.default.yaml`, delete only the `NetworkPolicy/cnpg-default` document and its preceding transitional comment (preserve Cluster, backup, PodMonitor, and all other documents).
- In `otel-agent-trace-connector.yaml`, delete only `NetworkPolicy/otel-agent-trace-connector` and update header comments that say the NetworkPolicy admits only the gateway (authorization is now via the AP); preserve Deployment/Service/SA/PDB/PodMonitor.

Do not delete unrelated NetworkPolicies (`nats`, `papra`, `rustfs`, `sleep-analyzer`, `weknora`, `woodpecker`, `argocd`) or any AP. Do not alter design rule 2 open ports' empty-source rule.

- [x] **Step 4: Assert, validate, commit, and open the PR.**

```bash
# No ipBlocks remain in any Istio AuthorizationPolicy repo manifest
for f in istio-authorizationpolicy-cnpg-default.yaml immich/istio-authorizationpolicies.yaml thanos/istio-authorizationpolicies.yaml; do test -f "$f" || { echo "missing $f"; false; }; done
if rg -n 'ipBlocks:' istio-authorizationpolicy-*.yaml immich/istio-authorizationpolicies.yaml thanos/istio-authorizationpolicies.yaml; then
  echo "unexpected ipBlocks remain"; false
fi
yq 'select(.kind=="AuthorizationPolicy" and .metadata.name=="thanos-query-allow") | .spec.rules' thanos/istio-authorizationpolicies.yaml
yq 'select(.kind=="AuthorizationPolicy" and .metadata.name=="thanos-receive-router-allow") | .spec.rules' thanos/istio-authorizationpolicies.yaml
test ! -e thanos/networkpolicies.yaml
test ! -e immich/networkpolicies.yaml
test -f cluster.default.yaml && test -f otel-agent-trace-connector.yaml
if rg -n 'kind: NetworkPolicy' cluster.default.yaml otel-agent-trace-connector.yaml; then
  echo "unexpected NetworkPolicy remains"; false
fi
if rg -n 'external-dns|remote-write-http' thanos/thanos-receive-router-service.yaml; then
  echo "unexpected router hostname or port 80 remains"; false
fi
git add istio-authorizationpolicy-cnpg-default.yaml immich/istio-authorizationpolicies.yaml thanos/istio-authorizationpolicies.yaml thanos/thanos-receive-router-service.yaml cluster.default.yaml otel-agent-trace-connector.yaml
git rm thanos/networkpolicies.yaml immich/networkpolicies.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "feat(istio): retire Phase 1 PodCIDR allowances and transitional NetworkPolicies"
git push -u origin feat/istio-phase1-retire
gh pr create --base main --head feat/istio-phase1-retire \
  --title "feat(istio): retire Phase 1 PodCIDR allowances and NetworkPolicies" \
  --body "Removes the remaining Phase 1 source ipBlocks from default/immich/thanos AuthorizationPolicies, replaces thanos-query:9090 with a design rule 2 open rule, makes thanos-receive-router:19291 principal-only and removes its LAN hostname, and deletes the 11 Phase 1 NetworkPolicies (default/cnpg-default, immich-server/postgres, seven thanos NPs, otel-agent-trace-connector). All callers are captured and verified via principals. Spec: docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers-design.md"
```

Expected: `rg` assertion finds no `ipBlocks:` in AP files; query YAML shows principal rules and a from-less open rule; router YAML shows principal rules only; both NP files absent; `cluster.default.yaml`/connector YAML have no `NetworkPolicy`; validators pass. Wait for merge and ArgoCD sync (`vmubtkube-a`, `immich`, `thanos`).

- [x] **Step 5: Post-merge live verification.**

```bash
# First run Common verification recipes: independent inventory/KSM UID block,
# per-replica target/remote-write checks, Thanos dedup=false writer checks, ztunnel capacity.
# Zero source ipBlocks in live Istio APs; all APs accepted; previous NPs gone
kubectl get authorizationpolicy -A -o json | jq -r '[.items[] | select(.spec.rules[]?.from[]?.source.ipBlocks != null)] | length'
kubectl get authorizationpolicy -A -o json | jq -r '.items[] | [.metadata.namespace,.metadata.name,([.status.conditions[]?|select(.type=="ZtunnelAccepted")|.status]|join(","))] | @tsv' | sort
for ns in default immich thanos monitoring; do
  out=$(kubectl -n "$ns" get networkpolicy -o name)
  if test -n "$out"; then echo "unexpected networkpolicy in $ns: $out"; false; fi
done
test -z "$(yq 'select(.kind=="NetworkPolicy") | .metadata.name' cluster.default.yaml)"
# Policy shape snapshot
kubectl -n thanos get authorizationpolicy thanos-query-allow thanos-receive-router-allow -o yaml
kubectl -n default get authorizationpolicy cnpg-default-allow -o yaml
kubectl -n immich get authorizationpolicy immich-postgres-allow immich-server-allow -o yaml
# End-to-end health from Prometheus/Thanos/Alertmanager/Grafana/CNPG
kubectl -n monitoring port-forward pod/prometheus-prom-kp-prometheus-0 19090:9090 >/tmp/prom-pf.log 2>&1 & PF=$!
trap 'kill "$PF" 2>/dev/null || true; rm -f /tmp/prom-pf.log' EXIT
sleep 1
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=count(up == 1)' | jq -r '.data.result[0].value[1]'
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=count(up{job=~"default/postgres|immich/postgres|immich-server|envoy|thanos-.*|caching-bucket-memcached-metrics|index-cache-memcached-metrics|thanos/thanos-receive-controller"} == 1)' | jq -r '.data.result[0].value[1]'
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=ALERTS{alertname="IstioPodNotCaptured"}' | jq '.data.result | length'
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=sum(rate(prometheus_notifications_errors_total[5m]))' | jq -c '.data.result[0]'
kill "$PF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/prom-pf.log
kubectl -n thanos port-forward svc/thanos-query 19095:9090 >/tmp/tq-pf.log 2>&1 & TQ=$!
trap 'kill "$TQ" 2>/dev/null || true; rm -f /tmp/tq-pf.log' EXIT
sleep 1
for c in vmubtkube-a ext; do
  curl -fsSG http://127.0.0.1:19095/api/v1/query --data-urlencode "query=count by (prometheus_replica) (up{cluster=\"$c\"})" --data-urlencode 'dedup=false' \
    | jq -e --arg c "$c" '(.status=="success") and (.data.result|length)>=2 and all(.data.result[]; (.value[1]|tonumber)>0)' >/dev/null \
    || { echo "$c missing/failing replica writers"; false; }
  curl -fsSG http://127.0.0.1:19095/api/v1/query --data-urlencode "query=time() - max by (prometheus_replica) (timestamp(up{cluster=\"$c\"}))" --data-urlencode 'dedup=false' \
    | jq -e --arg c "$c" '(.status=="success") and (.data.result|length)>=2 and all(.data.result[]; (.value[1]|tonumber)<600)' >/dev/null \
    || { echo "$c writer staleness/unexpected series"; false; }
done
kill "$TQ" 2>/dev/null || true; trap - EXIT; rm -f /tmp/tq-pf.log
# Direct LAN/end-to-end checks (read-only; 415 = gRPC endpoint, connect only; no payload/credentials).
# Run from a LAN client. Repeat the query check: a source-restricted rule fails
# only when the ingress node also hosts the chosen pod.
Q=$(kubectl -n thanos get svc thanos-query -o jsonpath='{.spec.clusterIP}')
for i in $(seq 20); do curl -fsS -o /dev/null --max-time 8 "http://$Q:9090/-/ready" || { echo "thanos-query LAN request $i failed"; false; }; done
RW=$(kubectl -n thanos get svc thanos-receive-router -o jsonpath='{.spec.clusterIP}')
if curl -sS -o /dev/null --max-time 8 "http://$RW:19291/"; then echo "router 19291 still open to the LAN"; false; fi
curl -fsS --max-time 8 http://prometheus.k8s.somemissing.info:9090/-/ready | grep -qx 'Prometheus Server is Ready.'
curl -fsS --max-time 8 http://prometheus-ext.k8s.somemissing.info:9090/-/ready | grep -qx 'Prometheus Server is Ready.'
curl -fsSk --max-time 8 https://grafana.k8s.somemissing.info/api/health | jq -e '.database == "ok"' >/dev/null
code=$(timeout 8 curl -k --http2 -sS -o /dev/null -w '%{http_code}' https://agents-otel.k8s.somemissing.info:4317/ || true); [ "$code" = 415 ] || { echo "gateway direct HTTP $code"; false; }
code=$(timeout 8 curl -k --http2 -sS -o /dev/null -w '%{http_code}' https://otel-collector.k8s.somemissing.info:4317/ || true); [ "$code" = 415 ] || { echo "central OTLP direct HTTP $code"; false; }
timeout 8 bash -c 'exec 3<>/dev/tcp/syslog.k8s.somemissing.info/514' || { echo "syslog TCP connect failed"; false; }
kubectl -n monitoring get configmap prom-kp-grafana-datasource -o json | jq -r '.data["datasource.yaml"]' | grep -A3 'type: alertmanager'
kubectl -n monitoring get authorizationpolicy alertmanager-allow -o yaml | grep -F 'prom-grafana'
kubectl get clusters.postgresql.cnpg.io -A -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,READY:.status.readyInstances,PHASE:.status.phase'
kubectl -n monitoring get pods -l app.kubernetes.io/name=prometheus -o json | jq -r '.items[] | [.metadata.name,.metadata.labels["istio.io/dataplane-mode"],(.metadata.annotations["ambient.istio.io/redirection"]//"missing")] | @tsv'
kubectl -n monitoring get pods -l app.kubernetes.io/part-of=otel-agent-trace-connector -o json | jq -r '.items[] | [.metadata.namespace,.metadata.name,.metadata.annotations["ambient.istio.io/redirection"]//"missing"] | @tsv'
kubectl -n monitoring get pod prom-grafana-0 alertmanager-prom-kp-alertmanager-0 -o json | jq -r '.items[] | [.metadata.name,.metadata.annotations["ambient.istio.io/redirection"]//"missing"] | @tsv'
kubectl -n monitoring get pods -l app.kubernetes.io/name=opentelemetry-collector -o json | jq -r '.items[] | [.metadata.name,.metadata.annotations["ambient.istio.io/redirection"]//"missing"] | @tsv'
```

Expected: independent inventory/KSM UID block passed for every expected caller/destination on both kp replicas; live AP `ipBlocks` count 0; all APs `ZtunnelAccepted=True`; no Phase 1 NPs in default/immich/thanos/monitoring; query AP shows principal rules + from-less rule; router AP shows principal rules only; per-replica target health matches the derived expected inventory (plan-time baseline 200 kp / 15 ext; original Phase 0 26-target subset included, not used as current meshed count); each replica remote-write healthy; `IstioPodNotCaptured` 0; notification errors 0; both Thanos tenants (`vmubtkube-a`, `ext`) data/freshness/no warnings with both `prometheus_replica` writers for `vmubtkube-a` and `ext` using `dedup=false`; direct Prometheus LAN readiness, Grafana LAN health, gateway/central OTLP HTTP/2 415 reachability and syslog TCP connect pass; Grafana Alertmanager datasource config/policy present and live flow verified or recorded pending; CNPG healthy; all captured pods redirection enabled. Run the ztunnel capacity check recipe and record results; stop if thresholds are exceeded. Check ztunnel logs for no new denies (other than the deliberate LAN request to router `19291`) and positive principal flows (server/router/CNPG/Prometheus/Grafana/OTel). Do not expect denies on design rule 2 open ports (`thanos-query:9090`, Prometheus `9090`, Grafana `3000`, central `4317/4318/5140`, gateway `4317/4318`). Optional human-approved negative probes (only with explicit approval and Job cleanup): wrong-SA ambient Job → captured CNPG `8000` / immich `8081` / thanos-store `10902` / Alertmanager `9093` / connector `8888` should be denied by destination ztunnel with `allow policies exist, but none allowed` naming the wrong identity; plaintext unmeshed probe to those captured destinations should be denied by destination ztunnel (record layer).

- [x] **Step 6: Rollback.**

**Retirement rollback alone is not a blanket caller rollback.** Reverting the retirement PR restores the original PodCIDR `ipBlock` rules, the two deleted NP files, removes the from-less design rule 2 open rule on query, and restores the router hostname and port `80` (principal rules remain). Those original PodCIDR rules covered Phase 0 destinations; they do not create IP fallbacks for destinations newly introduced by Phase 1 (Alertmanager, OTel collector/logs/gateway/connector). After retirement, a still-captured caller also cannot leave the mesh while its destination remains principal-only.

Default rollback is **strict reverse capture order**, reverting retirement first: retirement → Alertmanager → otel-logs → projectcontour collector → central collector → connector → gateway → Grafana → prometheus-kp → prometheus-ext → CNPG operator. That order preserves every dependency and keeps captured destinations reachable until their callers are unmeshed.

If a selective rollback is unavoidable while later callers remain captured, first identify and handle dependents: `prom-kp-prometheus` calls Alertmanager `9093`/`8080` and OTel `8888`; `prometheus-ext` and `prom-grafana` call Alertmanager `9093`; `otel-agent-gateway` calls connector `4317`. All three router writers (`prom-kp-prometheus`, `prometheus-ext`, `otel-agent-trace-connector`) need the restored `ipBlock` on `19291` before they can leave the mesh. Roll back those still-captured dependents first, **or** obtain explicit human approval to restore a narrowly scoped plaintext allowance for each still-captured dependent and remove it once the caller is unmeshed. Revert the retirement PR first (or otherwise restore the caller's original IP/open-port allowance), verify the restored APs/NPs are accepted/live with `kubectl get`, then revert only the target capture PR. Do not assume retirement rollback restores IP fallbacks for Phase 1-new destinations. Verify policies accepted, targets/tenants/capture alert, and no denies after every step; record any emergency exception immediately and remove it once the caller is unmeshed.

**Completion gate:** PR merged; zero source `ipBlocks` in live APs; all 11 Phase 1 NPs gone; all Phase 1 callers captured and inventory/KSM/UID, targets, LAN endpoints, flows/tenants healthy; ztunnel capacity recorded; capture alert quiet; no unexplained denies; strict reverse rollback procedure (including dependency caveat) recorded.

---

### Task 17: Phase 1 runbook update and live audit

**Files:**
- Modify: `docs/istio-ambient-runbook.md` (top summary, sections 1, 2, 3, 6, 7, 8, and new section 9; preserve historical audit rows while correcting stale live-state claims in 7/8)
- Optional: update `TODO.md` only if a new Phase 1 follow-up needs tracking (do not rewrite unrelated entries)

**Interfaces:** Consumes all Tasks 1–16 merged, ArgoCD Synced/Healthy, and live verification; produces durable Phase 1 documentation/audit record including identities, policies, verification evidence, deferred items, rollback.

- [x] **Step 1: Branch from latest origin/main and run the read-only live audit.**

```bash
git fetch origin
git worktree add .worktrees/istio-phase1-runbook -b docs/istio-phase1-runbook origin/main
cd .worktrees/istio-phase1-runbook
date -u '+%Y-%m-%dT%H:%M:%SZ'
kubectl config current-context
kubectl get ns -l istio.io/dataplane-mode=ambient
kubectl get pods -A -l istio.io/dataplane-mode=ambient -o json \
  | jq -r '.items[] | [.metadata.namespace,.metadata.name,.status.phase,.spec.serviceAccountName,(.spec.automountServiceAccountToken|tostring),(.metadata.annotations["ambient.istio.io/redirection"]//"missing"),(.metadata.annotations["cni.projectcalico.org/allowedSourcePrefixes"]//"none")] | @tsv' | sort
kubectl get authorizationpolicy -A -o json \
  | jq -r '.items[] | [.metadata.namespace,.metadata.name,([.status.conditions[]?|select(.type=="ZtunnelAccepted")|.status]|join(","))] | @tsv' | sort
kubectl get authorizationpolicy -A -o json \
  | jq -r '[.items[] | select(.spec.rules[]?.from[]?.source.ipBlocks != null)] | length'
kubectl get networkpolicy -A -o name | sort
kubectl get applications -n argocd -o custom-columns='APP:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status' | sort
kubectl get clusters.postgresql.cnpg.io -A -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,READY:.status.readyInstances,PHASE:.status.phase'
# Run Common verification recipes: independent Phase 1 inventory/KSM UID check,
# per-replica Prometheus target/remote-write checks, Thanos dedup=false writer checks,
# ztunnel capacity check (use the trap-cleaned recipes from Tasks 4, 6, 11, 12, 13, 14, 15, 16).
# Direct LAN/end-to-end checks (read-only; no payload/credentials):
curl -fsS --max-time 8 http://prometheus.k8s.somemissing.info:9090/-/ready | grep -qx 'Prometheus Server is Ready.'
curl -fsS --max-time 8 http://prometheus-ext.k8s.somemissing.info:9090/-/ready | grep -qx 'Prometheus Server is Ready.'
curl -fsSk --max-time 8 https://grafana.k8s.somemissing.info/api/health | jq -e '.database == "ok"' >/dev/null
code=$(timeout 8 curl -k --http2 -sS -o /dev/null -w '%{http_code}' https://agents-otel.k8s.somemissing.info:4317/ || true); [ "$code" = 415 ] || { echo "gateway direct HTTP $code"; false; }
code=$(timeout 8 curl -k --http2 -sS -o /dev/null -w '%{http_code}' https://otel-collector.k8s.somemissing.info:4317/ || true); [ "$code" = 415 ] || { echo "central OTLP direct HTTP $code"; false; }
timeout 8 bash -c 'exec 3<>/dev/tcp/syslog.k8s.somemissing.info/514' || { echo "syslog TCP connect failed"; false; }
kubectl -n monitoring get configmap prom-kp-grafana-datasource -o json | jq -r '.data["datasource.yaml"]' | grep -A3 'type: alertmanager'
kubectl -n monitoring get authorizationpolicy alertmanager-allow -o yaml | grep -F 'prom-grafana'
```

Expected: zero namespace labels; all intended ambient pods running and captured (verify full inventory/KSM UID sets; baseline + 21 = 55 Running is a planning-time observation plus any HPA/node-count drift); all 31 APs accepted; zero live AP ipBlocks; no Phase 1 NPs (only unrelated namespace NPs); all Applications Synced/Healthy; CNPG clusters healthy; independently derived expected targets up per replica (plan-time baseline 200 kp / 15 ext; include original Phase 0 26-target subset), remote-write healthy, Thanos writers fresh with `dedup=false`/no warnings; `IstioPodNotCaptured` 0; direct Prometheus LAN, Grafana LAN, gateway/central OTLP 415, syslog TCP checks pass; Grafana Alertmanager datasource config/policy verified and live flow verified or pending; Prometheus/OTel/Grafana/Alertmanager flows verified (idle flows marked); ztunnel CPU/memory/throttling within thresholds. Record exact command results in the PR body/docs; do not print secrets or full ztunnel dumps.

- [x] **Step 2: Update the runbook.**

Update `docs/istio-ambient-runbook.md`:
- Top intro: Phase 1 spec/plan links and audit date; state Phase 0 counts are historical where superseded.
- Section 1: add the Phase 1 callers and identities; note pod-level only, no namespace labels; note deferred barman/monitoring namespace labels.
- Section 2: update AuthorizationPolicy list/count (21 → live count, expected 31), rules and NetworkPolicy allowances; state the 11 Phase 1 NPs (10 transitional destination NPs and the trace connector's own NP) are deleted; list design rule 2 LAN ports and remaining unrelated NPs; explain no paired inner+15008 remains in default/immich/thanos.
- Section 3: update/annotate traffic matrix rows that changed (CNPG operator, Prometheus, Grafana, OTel, Alertmanager, remote-write, queries) and add Phase 1 rows if needed; keep historical original audit rows clearly marked.
- Section 6: update operational notes for Phase 1: strict reverse capture/rollback order (retirement → Alertmanager → otel-logs → projectcontour collector → central collector → connector → gateway → Grafana → prometheus-kp → prometheus-ext → CNPG operator), dependency caveat that reverting retirement restores only original PodCIDR fallbacks and not Phase 1-new destination policies (`prom-kp-prometheus` → Alertmanager/OTel, `prometheus-ext`/`prom-grafana` → Alertmanager, `otel-agent-gateway` → connector), capture alert/KSM checks, channel/LAN/open-port risks, legacy plaintext/auth follow-up, Prometheus rollout transient behavior, ztunnel fail-closed scope and resource headroom, CNPG webhook dependence on ztunnel on the operator node (nine `failurePolicy: Fail` webhooks can block CNPG CR writes/ScheduledBackups), no namespace labels yet.
- Section 6/9: record the accepted link-local risk after NP deletion: any host-network process on the same node can reach every port on those formerly-NP-selected pods through `169.254.7.127/32` and bypass ztunnel; this matches design rule 4 and is already true for workloads without a NetworkPolicy.
- Add section 9 "Phase 1 shared caller enrollment": scope/order, identities/automount table, final policy matrix/rules, NP removals, validation/audit evidence (actual counts/UIDs/time), ztunnel capacity observations, rollback, deferred follow-ups (`monitoring`/`cnpg-system` namespace labels, barman, legacy TLS/auth endpoints, HyperDX/rustfs later, Phase 2 handoff).
- Sections 7–8: correct stale live-state lists/audit claims (e.g. section 7 "Unmeshed: CNPG operator ..., Prometheus"; section 8 "Not enrolled: every pod in monitoring") while preserving historical audit row context; also fix section 3 row 18 omitting `prom-kp` as a `thanos-query:9090` caller.
- Remove or replace stale sentences contradicted by live state (e.g. "every pod in monitoring unmeshed", "CNPG operator unmeshed", "21 APs" if no longer true, "transitional NPs remain" for Phase 1 destinations), using `rg` checks after editing.

- [x] **Step 3: Assert docs, validate, commit, and open the PR.**

```bash
git diff -- docs/istio-ambient-runbook.md | head -200
rg -n 'Phase 1|shared caller|no namespace labeled|rule-2|transitional' docs/istio-ambient-runbook.md | head -80
git add docs/istio-ambient-runbook.md
git diff --cached --check
git commit -m "docs(istio): record Phase 1 shared caller rollout and audit"
git push -u origin docs/istio-phase1-runbook
gh pr create --base main --head docs/istio-phase1-runbook \
  --title "docs(istio): record Phase 1 shared caller rollout and audit" \
  --body "Updates the ambient runbook for Phase 1: identities, final policies, design rule 2 LAN ports, removed PodCIDR/NetworkPolicies, ztunnel capacity and accepted link-local/CNPG-webhook risks, verification evidence, rollback, and deferred namespace-label/legacy follow-ups. Spec: docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-phase-1-shared-callers-design.md"
```

Expected: docs-only diff clean; no stale live-state claims; PR merged (or ready for human review per workflow). No manifest validators required for docs-only; if `TODO.md` edited, `git diff --check` only.

- [x] **Step 4: Rollback.**

Docs-only revert is a no-op for cluster state. Do not revert earlier manifest PRs without following Task 16 rollback order.

**Completion gate:** runbook/index docs merged; audit evidence recorded; deferred items listed; no open Phase 1 verification issues.

---

## Final Phase 1 completion checklist

- [x] All 15 capture/pre-stage PRs plus retirement and docs tasks merged (17 tasks), each with ArgoCD Synced/Healthy.
- [x] CNPG operator, all 4 Prometheus pods, Grafana, 14 OTel pods, and Alertmanager captured with expected SAs/automount; `barman-cloud` and the rest of `monitoring` remain unmeshed; no namespace labels.
- [x] 31 AuthorizationPolicies live/all `ZtunnelAccepted=True`; zero source `ipBlocks`; design rule 2 open ports documented and verified; metrics/admin/peer ports principal-only.
- [x] 11 Phase 1 NetworkPolicies deleted (10 transitional destination NPs plus the connector's own NP); no paired inner+15008 rules remain in default/immich/thanos; only unrelated NPs remain.
- [x] Independently derived expected Prometheus targets up per replica (plan-time baseline 200 kp / 15 ext; include original Phase 0 26-target subset); remote-write/Thanos writers fresh with `dedup=false` and no warnings; direct Prometheus/Grafana LAN checks, OTLP HTTP/2 415 and syslog TCP connect pass; Alertmanager/Grafana/OTel/CNPG flows healthy (idle flows marked); Grafana Alertmanager datasource config/policy verified and live flow verified through the Grafana API on 2026-12-23; capture alert `IstioPodNotCaptured` quiet on both Prometheus replicas; ztunnel CPU <0.4 cores, memory <400Mi, no sustained throttling; restarts watched.
- [x] Runbook section 9 and updates merged; deferred items and accepted risks recorded (`monitoring`/`cnpg-system` namespace labels, barman, legacy TLS/auth/plain endpoints, HyperDX/rustfs Phase 3, link-local broad port reach, CNPG webhook ztunnel dependency, Phase 2 handoff).
