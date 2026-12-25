# Istio ambient roll-out completion — Phase 2 (existing namespaces) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Finish the namespaces already in the ambient mesh: confirm no PodCIDR/paired-`15008` rules remain in `default`/`immich`/`weknora`/`thanos`, enroll WeKnora Postgres with its own ServiceAccount and policies, switch `immich`/`weknora`/`thanos` from pod labels to namespace labels, remove WeKnora's transitional NetworkPolicy, and record the Phase 2 audit in the runbook.

**Architecture:** First validate namespace labeling on `immich` and `thanos`, where every workload is already captured, then clean their pod-level ambient labels in bounded rollout batches. Then pre-stage the WeKnora Postgres dedicated SA (`weknora-postgres`), principal-only AuthorizationPolicy, and temporary outer-only `15008` plus link-local kubelet-probe NetworkPolicy rules; migrate the CNPG Cluster's immutable `serviceAccountName` and RoleBinding subjects while unmeshed; capture through the `weknora` namespace label; retire `NetworkPolicy/weknora-postgres`; and remove WeKnora pod labels. Namespace labels capture existing pods dynamically through istio-cni's namespace informer and also capture future VolSync mover pods. `default` remains pod-level for Phase 3. No new PodCIDR rules, paired inner+`15008` rules, namespace labels outside these three, or alert-rule changes are in scope.

**Tech Stack:** Istio 1.32.2 ambient (ztunnel, AuthorizationPolicy, istio-cni), Kubernetes 1.37.3+, Calico 3.33.1 IPIP, CloudNativePG 1.31.0, VolSync, kube-prometheus-stack 96.9.3 (Prometheus Operator), ArgoCD Applications, Helm (`immich` chart 0.14.0, `valkey` 1.1.1, `cloudpirates/memcached` 0.14.15), yq, jq, kubeconform, pluto, promtool.

**Spec:** `docs/superpowers/specs/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces-design.md`

> **Status: complete (2026-12-24).** All tasks landed in PRs #1952, #1953,
> #1959, #1962, #1963, #1964, #1966, #1971, #1973, #1975, and #1976; the final
> audit is in `docs/istio-ambient-runbook.md` section 10. The checkboxes below
> are marked complete; the dated baseline counts in the state note are
> historical.
>
> **State note:** Baseline observations are from the 2026-12-23 read-only audit immediately after Phase 1 and the post-Phase-1 documentation updates. Counts are dated observations (HPA/node/log/target drift is possible); verify full live pod UID sets and independently derived controller/CNPG inventories rather than treating fixed counts as invariants.
>
> **Rule references:** `design rule N` means the high-level design's Decision rules; `runbook pattern rule N` means the numbered rules in `docs/istio-ambient-runbook.md`.

## Global Constraints

- **Scope is Phase 2 only.** In scope: `immich`, `weknora`, `thanos` namespace labels and pod-label cleanup; WeKnora Postgres SA/policy/capture/NP retirement; read-only confirmation for `default`, `thanos-query` rule 2, router principal-only; final runbook/audit update. Out of scope: `default` namespace label and its workloads, Phase 3 namespaces (`papra`, `sleep-analyzer`, `nats`, `rustfs`, rest of `projectcontour`, `hyperdx`, `argocd`, `woodpecker`, `media`), `monitoring`/`cnpg-system` namespace labels, `barman-cloud`, splitting WeKnora app/docreader SAs, waypoints, L7 policy, sidecars, `PeerAuthentication`, egress policy, new `ipBlock`s, and any change to `istio-alerts.yaml`, KSM allowlists, or promtool tests.
- **One PR per task.** Branch each task from current `origin/main` in an isolated worktree; open its PR; do not start the next task until the previous PR is merged, ArgoCD is Synced/Healthy (including root/child Applications), and live verification passes. The spec and this plan must be merged before implementation Task 1 (assert both exist at task start). Never push to `main`.
- **Git hygiene and delegation:** preserve unrelated working-tree changes; stage explicit paths only (`git add <path>...`); never use blanket `git add`; run `git diff --cached --check` before committing. The orchestrator commits, merges, and performs live-cluster mutations; implementers edit files only and must not stage, commit, push, or mutate the cluster. Record the spec/plan path in every PR body.
- **Namespace label before pod-label cleanup (design rule 6):** add a namespace's ambient label and verify capture before removing any pod-level ambient label in that namespace. Never remove pod labels and rely on an unverified namespace label; never remove a namespace label while pod labels are still absent without first restoring per-pod labels (see Rollback). Namespace label additions/removals must not trigger pod restarts; pod template label removals do trigger controller rollouts and require their own verification.
- **Policy-before-capture and one layer per workload (design rule 9):**
  1. Pre-stage WeKnora Postgres `AuthorizationPolicy`, dedicated SA, temporary `15008` NetworkPolicy rule, and temporary link-local kubelet-probe rule in a policy-only PR. They are inert while Postgres is unmeshed; pre-staging keeps the capture PR label-only and avoids cross-Application sync races.
  2. Migrate the CNPG Cluster to `serviceAccountName: weknora-postgres` only after the SA exists and both CNPG RoleBindings have been pre-patched with the new SA subject. Wait for rollout and verify before removing the old `weknora` subject. `spec.serviceAccountName` is immutable once set; never remove it, the SA, or its RoleBindings in rollback.
  3. Capture WeKnora Postgres through the `weknora` namespace label PR. Verify all flows before deleting `NetworkPolicy/weknora-postgres` in a separate retirement PR.
  4. Never add an AuthorizationPolicy/source `ipBlock`, a PodCIDR rule, or a paired inner-port+`15008` NetworkPolicy rule. The only `ipBlock` allowed is the temporary, pre-staged link-local `169.254.7.127/32` -> TCP `8000` kubelet-probe rule on `NetworkPolicy/weknora-postgres` (runbook pattern rule 4b), which Task 10 deletes with the NetworkPolicy. Never remove an ALLOW policy while its workload remains captured (mesh-wide `istio-system/allow-nothing` fails closed).
- **No namespace labels on `default`; no default manifest changes.** `weknora-frontend` remains a `bypass-inbound-capture` boundary workload with `NetworkPolicy/weknora-frontend` and `weknora-frontend-allow-all`; never remove that boundary policy. `thanos-query` keeps its design rule 2 `9090` from-less rule and principal-only other ports; the receive router stays principal-only on every port.
- **Namespace labels capture future pods.** VolSync mover Jobs in `immich` and `weknora` are outbound-only captured pods and need no AuthorizationPolicy; `IstioPodNotCaptured` ignores completed pods. Do not add a pod override unless a future workload is explicitly reviewed as an opt-out (`istio.io/dataplane-mode: none`).
- **Validation gates:** stage explicit file paths before running validators (`.ci/validate.sh` uses `git ls-files`). For every manifest change run `sh .ci/validate.sh` and `sh .ci/validate-pluto.sh`; for Helm values/chart changes (`immich/application.immich.yaml`, `application.thanos-caching-bucket.yaml`, `application.thanos-index-cache.yaml`, `weknora/application.weknora-app.yaml`, `weknora/application.weknora-valkey.yaml`) also validate with `sh .ci/validate-helm.sh` using the non-aborting handling in Tasks 2, 4 and 11. Local Helm 3.14.3 has a known pre-existing failure on the `immich/application.immich.yaml` chart render (external schema `$ref` / unsupported flag in the renderer; see its comment). Because the script aborts at the first failing app, local coverage stops at `immich/application.immich.yaml`; charts ordered after it (including `weknora/application.weknora-app.yaml`) may have no local validation, so CI `validate-helm` must pass before merge and is authoritative. Record the log, independently render touched apps after the abort if local coverage is needed, and use `SKIP=helm-validate` for the local commit hook only when the abort is the known Immich case. No PrometheusRule changes are expected in any task.
- **No secrets / safe evidence:** never print, save, or paste certificate, private-key, token, or Secret values. Never print the full ztunnel `config_dump` (it contains workload certificates); always filter with jq to namespaces/names/ServiceAccounts/protocols only. Port-forwards must use PID/trap cleanup. Do not print RoleBinding `resourceVersion`/managedFields noise; print subjects only. Optional probe Jobs require explicit human approval, must use the Job-owned helper in `docs/superpowers/plans/2026-12-20-istio-ambient.md`, and must be cleaned up by label in a trap; treat scheduling/image/exec failures as inconclusive, not denials. Record the actual denial layer.
- **Live safety:** verify `kubectl config current-context` is `kubernetes-admin@kubernetes` before every live step; if different, stop and report. Wait at least the 5-minute `IstioPodNotCaptured` window and controller rollouts before declaring success. Check `IstioPodNotCaptured`, `IstioPolicyDenials`, `CNPG*`, `WeKnora*`, `PrometheusExt*`, and OTel alert rules on both `prom-kp` replicas. Never query through Thanos for `kube_pod_labels`/`kube_pod_annotations`/`kube_namespace_labels` (dropped from remote write); query local `prom-kp`.
- **Capacity:** check every desired ztunnel pod after the namespace transitions, WeKnora capture, and final cleanup; stop and roll back if sustained CPU > 0.4 cores, memory > 400 MiB, or sustained CFS throttling appears (limits 500m/512 MiB). Treat isolated low background throttling like Phase 1 as an observation only when it decays below threshold in the next sample; two consecutive samples over threshold are sustained.
- **Rollback order:** For cleanup rollback, restore pod labels and verify capture, then remove the namespace label. For WeKnora after retirement, restore `NetworkPolicy/weknora-postgres` (including its temporary `15008` and link-local probe rules), verify capture, then remove the namespace label. Keep the permanent WeKnora SA/RoleBindings and never revert `spec.serviceAccountName` in place. Never remove an ALLOW policy while its workload remains captured.

## Common verification recipes

Run from the task worktree; substitute namespaces/selectors as noted. Store no secrets.

```bash
# Context and Application health
kubectl config current-context                 # expect kubernetes-admin@kubernetes
kubectl -n argocd get application <app> -o jsonpath='{.status.sync.status}{"\t"}{.status.health.status}{"\n"}'
kubectl -n argocd get applications -o json \
  | jq -r '[.items[] | select(.status.sync.status!="Synced" or .status.health.status!="Healthy") | .metadata.name] | @tsv'
# Expected: empty for a clean Phase 2 gate (allow transient Progressing during rollout).

# Pod inventory, capture, SA, automount, annotation and forbidden-option check
kubectl -n <ns> get pods -o json | jq -r '.items[] |
  [.metadata.name,.metadata.uid,.status.phase,.spec.serviceAccountName,
   (.spec.automountServiceAccountToken|tostring),
   (.metadata.labels["istio.io/dataplane-mode"]//"-"),
   (.metadata.annotations["ambient.istio.io/redirection"]//"missing"),
   (.metadata.annotations["ambient.istio.io/bypass-inbound-capture"]//"-"),
   (.metadata.annotations["cni.projectcalico.org/allowedSourcePrefixes"]//"none")] | @tsv' | sort

# Namespace label and KSM namespace-label branch (both Prometheus replicas)
kubectl get ns immich weknora thanos -o json | jq -r '.items[] | [.metadata.name, (.metadata.labels["istio.io/dataplane-mode"]//"-")] | @tsv'
# Expected after Task 9: all three show ambient; before Task 9: labels appear as tasks complete.

# Run per Prometheus replica (pod-0 on 19090, pod-1 on 19091)
for i in 0 1; do
  port=$((19090 + i))
  kubectl -n monitoring port-forward "pod/prometheus-prom-kp-prometheus-${i}" "${port}:9090" >"/tmp/prom-pf-${i}.log" 2>&1 &
  PF=$!
  trap 'kill "$PF" 2>/dev/null || true; rm -f /tmp/prom-pf-*.log' EXIT
  sleep 1
  echo "=== prometheus-prom-kp-prometheus-${i} namespace labels ==="
  curl -fsSG "http://127.0.0.1:${port}/api/v1/query" \
    --data-urlencode 'query=count by (namespace) (max by (namespace) (kube_namespace_labels{label_istio_io_dataplane_mode="ambient"}))' \
    | jq -r '.data.result[] | [.metric.namespace,.value[1]] | @tsv' | sort
  curl -fsSG "http://127.0.0.1:${port}/api/v1/query" \
    --data-urlencode 'query=count(count by (namespace) (kube_namespace_labels{label_istio_io_dataplane_mode="ambient"}))' \
    | jq -r '.data.result[0].value[1] // "0"'
  curl -fsSG "http://127.0.0.1:${port}/api/v1/query" \
    --data-urlencode 'query=ALERTS{alertname="IstioPodNotCaptured"}' | jq '.data.result | length'
  curl -fsSG "http://127.0.0.1:${port}/api/v1/query" \
    --data-urlencode 'query=ALERTS{alertname="IstioPolicyDenials"}' | jq '.data.result | length'
  curl -fsSG "http://127.0.0.1:${port}/api/v1/rules" \
    | jq -r '.data.groups[].rules[]
        | select(.name|test("IstioPodNotCaptured|IstioPolicyDenials|CNPG|WeKnora|PrometheusExt|OtelCollector|AgentGateway|AgentTraceConnector"))
        | [.name,.state,.health] | @tsv' | sort
  kill "$PF" 2>/dev/null || true; trap - EXIT; rm -f "/tmp/prom-pf-${i}.log"
done
# Expected on both replicas: namespace count equals the expected labeled-namespace set;
# ALERTS for both mesh alerts 0; every named rule family healthy (state inactive, health ok).

# CNPG and WeKnora backup health
kubectl -n weknora get clusters.postgresql.cnpg.io weknora -o json \
  | jq -r '[.status.phase,.status.readyInstances,.status.currentPrimary,
      ([.status.conditions[]? | select(.type=="ContinuousArchiving" or .type=="LastBackupSucceeded") | .type+"="+.status] | join(","))] | @tsv'
kubectl -n weknora get backups.postgresql.cnpg.io -o json \
  | jq -r '.items[] | [.metadata.name,.spec.cluster.name,.status.phase,(.status.stoppedAt//"-"),(.status.completionTime//"-")] | @tsv' | sort | tail -5
# Expected: healthy, readyInstances 1 (weknora), ContinuousArchiving=True, LastBackupSucceeded=True; latest daily backup Completed.
# Record the SA-migration and capture timestamps, then verify WAL archiving and Barman metrics move past them
# (per prom-kp replica; port-forward on 19090/19091 with trap cleanup):
#   curl -fsSG .../api/v1/query --data-urlencode 'query=max by (namespace,pod) (cnpg_pg_stat_archiver_last_archived_time{namespace="weknora"})'
#   curl -fsSG .../api/v1/query --data-urlencode 'query=max by (namespace,pod) (barman_cloud_cloudnative_pg_io_last_available_backup_timestamp{namespace="weknora"})'
# Require last_archived_time greater than the transition timestamp, Barman metric >0 present,
# no CNPG.* or OtelCollector.* alerts, and a completed scheduled Backup with completionTime after the transition
# before closing Phase 2 (see Tasks 8, 9 and 12).
```

Capture-alert UID checks after namespace labels are live:

```bash
# Derive the expected Running non-hostNetwork ambient set dynamically from the
# currently labeled namespaces plus pod-level ambient labels, never from annotations.
kubectl get ns -l istio.io/dataplane-mode=ambient -o json | jq -r '.items[].metadata.name' | sort > /tmp/phase2-labeled-namespaces.txt
LABELED_JSON=$(jq -R -s 'split("\n") | map(select(length>0))' /tmp/phase2-labeled-namespaces.txt)
kubectl get pods -A -o json | jq -r --argjson labeled "$LABELED_JSON" '
  .items[] as $p |
  select($p.status.phase=="Running" and ($p.spec.hostNetwork|not)) |
  select(($p.metadata.labels["istio.io/dataplane-mode"]//"") != "none") |
  select((($labeled | index($p.metadata.namespace)) != null)
    or (($p.metadata.labels["istio.io/dataplane-mode"]//"") == "ambient")) |
  [$p.metadata.namespace,$p.metadata.name,$p.metadata.uid] | @tsv' | sort > /tmp/phase2-expected-running.tsv
kubectl get pods -A -o json | jq -r '
  .items[] | select(.status.phase=="Running" and (.spec.hostNetwork|not)) |
  select(.metadata.annotations["ambient.istio.io/redirection"]=="enabled") |
  [.metadata.namespace,.metadata.name,.metadata.uid] | @tsv' | sort > /tmp/phase2-live-captured.tsv
diff -u /tmp/phase2-expected-running.tsv /tmp/phase2-live-captured.tsv
# Expected: empty diff. Before Task 9, unmeshed weknora-1 is excluded because the
# weknora namespace is not labeled and the pod has no ambient label. VolSync
# movers run every 30m in immich/weknora: a mover appearing/disappearing between
# snapshots or mid-capture can make these exact-set diffs fail transiently;
# re-run after the mover completes and treat an in-flight Running mover with
# redirection enabled as expected transient capture, not a gate failure.
```

Run the alert intent-side (before subtracting captured annotations) and
captured KSM UID queries on both `prom-kp` replicas, retaining `uid`
throughout, and diff each set against `/tmp/phase2-expected-running.tsv` and
`/tmp/phase2-live-captured.tsv` respectively:

```bash
INTENT_QUERY='max by (namespace, pod, uid) ((max by (namespace,pod,uid) (kube_pod_status_phase{phase="Running"} == 1) * on(namespace,pod,uid) group_left() max by (namespace,pod,uid) (kube_pod_info{host_network="false"}) * on(namespace,pod,uid) group_left() max by (namespace,pod,uid) (kube_pod_labels{label_istio_io_dataplane_mode="ambient"})) or (max by (namespace,pod,uid) (kube_pod_status_phase{phase="Running"} == 1) * on(namespace,pod,uid) group_left() max by (namespace,pod,uid) (kube_pod_info{host_network="false"}) * on(namespace) group_left() max by (namespace) (kube_namespace_labels{label_istio_io_dataplane_mode="ambient"}) unless on(namespace,pod,uid) max by (namespace,pod,uid) (kube_pod_labels{label_istio_io_dataplane_mode="none"})))'
CAPTURED_QUERY='max by (namespace, pod, uid) (kube_pod_annotations{annotation_ambient_istio_io_redirection="enabled"} == 1) and on(namespace,pod,uid) (max by (namespace,pod,uid) (kube_pod_status_phase{phase="Running"} == 1) * on(namespace,pod,uid) group_left() max by (namespace,pod,uid) (kube_pod_info{host_network="false"}))'
for i in 0 1; do
  port=$((19090 + i))
  kubectl -n monitoring port-forward "pod/prometheus-prom-kp-prometheus-${i}" "${port}:9090" >"/tmp/prom-pf-${i}.log" 2>&1 &
  PF=$!
  trap 'kill "$PF" 2>/dev/null || true; rm -f /tmp/prom-pf-*.log' EXIT
  sleep 1
  curl -fsSG "http://127.0.0.1:${port}/api/v1/query" --data-urlencode "query=$INTENT_QUERY" \
    | jq -r '.data.result[] | [.metric.namespace,.metric.pod,.metric.uid] | @tsv' | sort > "/tmp/ksm-intent-prom-kp-${i}.tsv"
  diff -u /tmp/phase2-expected-running.tsv "/tmp/ksm-intent-prom-kp-${i}.tsv"
  curl -fsSG "http://127.0.0.1:${port}/api/v1/query" --data-urlencode "query=$CAPTURED_QUERY" \
    | jq -r '.data.result[] | [.metric.namespace,.metric.pod,.metric.uid] | @tsv' | sort > "/tmp/ksm-captured-prom-kp-${i}.tsv"
  diff -u /tmp/phase2-live-captured.tsv "/tmp/ksm-captured-prom-kp-${i}.tsv"
  kill "$PF" 2>/dev/null || true; trap - EXIT; rm -f "/tmp/prom-pf-${i}.log"
done
# Expected: empty diffs for intent and captured UID sets on each replica; Running/hostNetwork
# filters exclude completed hook/mover pods and hostNetwork pods.
```

Filtered ztunnel identity dump (NEVER print/save the full dump):

```bash
ZT=$(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
kubectl -n istio-system port-forward "pod/$ZT" 15000:15000 >/tmp/ztunnel-pf.log 2>&1 &
ZTPF=$!; trap 'kill "$ZTPF" 2>/dev/null || true; rm -f /tmp/ztunnel-pf.log' EXIT
sleep 2
curl -fsS http://127.0.0.1:15000/config_dump \
  | jq -r '.workloads[] | select(.namespace == "immich" or .namespace == "weknora" or .namespace == "thanos") |
      [.namespace,.name,.serviceAccount,.protocol] | @tsv' | sort
kill "$ZTPF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/ztunnel-pf.log
# Expected: every in-scope pod present as HBONE; weknora Postgres uses SA weknora-postgres after capture.
```

Prometheus targets, alerts, and Thanos health:

```bash
# Per replica (19090/19091), inspect health and compare with the independently expected pods.
kubectl -n monitoring port-forward pod/prometheus-prom-kp-prometheus-0 19090:9090 >/tmp/prom-pf.log 2>&1 &
PF=$!; trap 'kill "$PF" 2>/dev/null || true; rm -f /tmp/prom-pf.log' EXIT
sleep 1
curl -fsS http://127.0.0.1:19090/api/v1/targets \
  | jq -r '.data.activeTargets[] | select(.labels.namespace|IN("immich","weknora","thanos")) |
      [.labels.job,.labels.namespace,.labels.pod,.health] | @tsv' | sort
curl -fsS http://127.0.0.1:19090/api/v1/targets \
  | jq -r '.data.activeTargets as $t | [$t|length, ([$t[]|select(.health=="up")]|length), ([$t[]|select(.health!="up")]|length)] | @tsv'
curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=count(up)' \
  | jq -r '.data.result[0].value[1] // "missing"'
curl -fsSG http://127.0.0.1:19090/api/v1/query \
  --data-urlencode 'query=ALERTS{alertname=~"IstioPodNotCaptured|IstioPolicyDenials|CNPG.*|WeKnora.*|PrometheusExt.*|OtelCollector.*|AgentGateway.*|AgentTraceConnector.*"}' \
  | jq '.data.result | length'
# Expected: baseline 20 in-scope targets all up (re-derive after rollouts); activeTargets baseline
# 200/200 health up (count(up) is 183 because some jobs drop up; do not use it as the health gate); alerts 0.
# Check both prom-kp replicas and prometheus-ext replicas where relevant.
kill "$PF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/prom-pf.log

# Thanos tenant freshness/no-warnings (port-forward to svc/thanos-query, trap cleanup)
kubectl -n thanos port-forward svc/thanos-query 19095:9090 >/tmp/thanos-pf.log 2>&1 &
TPF=$!; trap 'kill "$TPF" 2>/dev/null || true; rm -f /tmp/thanos-pf.log' EXIT
sleep 1
for pair in "vmubtkube-a prometheus-prom-kp-prometheus-0 prometheus-prom-kp-prometheus-1" "ext prometheus-ext-0 prometheus-ext-1"; do
  set -- $pair; c=$1; a=$2; b=$3
  curl -fsSG http://127.0.0.1:19095/api/v1/query \
    --data-urlencode "query=time() - max by (prometheus_replica) (timestamp(up{cluster=\"$c\"}))" \
    --data-urlencode 'dedup=false' \
    | jq -e --arg a "$a" --arg b "$b" '(.status=="success") and ((.warnings//[])|length)==0 and (([.data.result[].metric.prometheus_replica]|sort)==([$a,$b]|sort)) and all(.data.result[]; (.value[1]|tonumber)<600)' >/dev/null
done
# For each tenant vmubtkube-a and ext, `dedup=false` is a query parameter and requires
# both prometheus_replica writers fresh (<600s) with no warnings.
# Independent trace-connector remote-write path (may be idle; record idle explicitly):
curl -fsSG http://127.0.0.1:19095/api/v1/query \
  --data-urlencode 'query=count by (collector_replica) (target_info{job=~".*claude.*|.*codex.*"})' \
  --data-urlencode 'dedup=false' | jq -c '{status,n:(.data.result|length),replicas:[.data.result[].metric.collector_replica],warnings:(.warnings//[])}'
kubectl -n monitoring logs deploy/otel-agent-trace-connector --since=10m | rg -i 'error|failed|refused|denied' || true
kill "$TPF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/thanos-pf.log
```

ztunnel capacity recipe (every desired pod required; empty or wrong count is a failure):

```bash
ZT_EXPECTED=$(kubectl -n istio-system get ds ztunnel -o jsonpath='{.status.desiredNumberScheduled}')
kubectl -n istio-system top pods -l app=ztunnel
kubectl -n monitoring port-forward pod/prometheus-prom-kp-prometheus-0 19090:9090 >/tmp/prom-pf.log 2>&1 & PF=$!
trap 'kill "$PF" 2>/dev/null || true; rm -f /tmp/prom-pf.log' EXIT
sleep 1
for q in \
  'sum by (pod) (rate(container_cpu_usage_seconds_total{namespace="istio-system",container="istio-proxy",pod=~"ztunnel-.*"}[10m]))' \
  'max by (pod) (container_memory_working_set_bytes{namespace="istio-system",container="istio-proxy",pod=~"ztunnel-.*"}) / 1024 / 1024' \
  'sum by (pod) (rate(container_cpu_cfs_throttled_periods_total{namespace="istio-system",pod=~"ztunnel-.*"}[5m]))'; do
  curl -fsSG http://127.0.0.1:19090/api/v1/query --data-urlencode "query=$q" \
    | jq -c --arg q "$q" '{q:$q, n:(.data.result|length), values:[.data.result[]|{pod:.metric.pod,v:(.value[1]|tonumber)}]}'
done
# Assert series count == ZT_EXPECTED=8; CPU <= 0.4, memory <= 400Mi, no sustained throttling
# (two consecutive 5m samples >0.25 periods/s on the same pod, or 10m >0.25). Record low background values.
kill "$PF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/prom-pf.log
```

Direct LAN checks (do not use only port-forwards):

```bash
curl -fsS https://immich.apps.somemissing.info/api/server/ping    # expected {"res":"pong"}
curl -fsSk https://weknora.k8s.somemissing.info/ -o /dev/null -w '%{http_code}\n' # expected 200/302 app response
THANOS_IP=$(kubectl -n thanos get svc thanos-query -o jsonpath='{.spec.clusterIP}')
curl -fsS "http://${THANOS_IP}:9090/-/ready"
# Exact endpoint behavior observed in execution is recorded; never treat port-forward as LAN evidence.
```

Assertion convention: task blocks use `set -euo pipefail`, so a failed `test` or command stops the block. When running an assertion interactively without `set -e`, use `false` rather than `exit 1` so the shell is not closed; stop and fix any failed assertion.

Helm validation handling for Tasks 2, 4 and 11 (do not let the known local failure abort the script):

```bash
set +e
sh .ci/validate-helm.sh > /tmp/phase2-helm-validate.log 2>&1
HELM_RC=$?
set -e
if [ "$HELM_RC" -ne 0 ]; then
  tail -80 /tmp/phase2-helm-validate.log
  grep -q 'immich/application.immich.yaml' /tmp/phase2-helm-validate.log || false
  # Only proceed if the log shows the known pre-existing local Helm 3.14.3
  # immich case. The script aborts at immich, so later apps (including weknora)
  # have no local coverage; record the log, independently render touched apps
  # if needed, require CI validate-helm to pass before merge, and use
  # SKIP=helm-validate for the local commit hook below. Otherwise stop and fix.
fi
# Commit later in the same block: normal git commit if HELM_RC=0, else SKIP=helm-validate git commit.
```

## Review Focus

1. **Namespace label must capture existing pods without restart, and cleanup rollouts must keep them captured:** istio-cni watches Namespace changes and enqueues pods, but a wrong label key/value or a pod-level `none` could leave new pods unmeshed; pinned by Tasks 1, 3, 9 live UID/annotation/AP checks and by Tasks 2, 4, 5, 6, 11 post-rollout capture checks, capture-alert quietness, and KSM UID diffs.
2. **WeKnora ServiceAccount migration and CNPG RBAC/backup breakage:** `serviceAccountName` is immutable and CNPG 1.31 does not update existing RoleBindings; pinned by Tasks 7, 8 assertions for SA automount false, subject pre-patch, pod rollout, old-subject removal, `kubectl auth can-i`, and backup/archiving checks; never print secrets.
3. **WeKnora Postgres policy incomplete or removed too early:** the operator might need 5432, the app/docreader shared SA might be wrong, or the temporary `15008` NP rule, link-local probe rule, or retirement could break app/operator/Prometheus/backup, kubelet probes, or the frontend boundary; pinned by Tasks 7–10 with exact AP/NP assertions (including the separate `169.254.7.127/32` -> `8000` probe rule), flow/deny checks, `weknora-1` Ready/restart-count checks, CNPG health, backup checks, and frontend LAN checks.
4. **Rolling pod-label cleanup disrupts Immich/Thanos:** removing pod template labels rolls controllers and can perturb query, remote write, ingest, cache, compact, or single-instance components; pinned by Tasks 2, 4, 5, 6 with rollout status, PDB/strategy checks, in-scope target checks, remote-write/tenant freshness, historical query/store cache checks, LAN checks, and ztunnel capacity.
5. **Capture alert/KSM namespace branch and future pod capture (VolSync movers):** the new namespace labels must feed KSM, the alert must stay healthy, and movers/future pods must be captured; pinned by Tasks 1, 3, 9, 12 with both-replica KSM namespace/UID queries, alert `ALERTS`/rule checks, VolSync mover inspection or recorded pending check, and manifest assertions that `default` is untouched and pod labels are actually removed from desired manifests.

---

### Task 1: Label the `immich` namespace for ambient capture

**Files:**
- Modify: `immich/namespace.immich.yaml`

**Interfaces:**
- Consumes: Application `immich` Synced/Healthy; five running `immich` pods (`immich-1`, `immich-2`, `immich-machine-learning`, `immich-server`, `immich-valkey`) captured by pod labels with SAs `immich`, `immich-machine-learning`, `immich-server`, `immich-valkey`; zero namespace ambient labels; no `immich` NetworkPolicies; 31 APs accepted and no source `ipBlocks`.
- Produces: `Namespace/immich` labeled `istio.io/dataplane-mode: ambient`; all five existing pods remain captured with unchanged UIDs/SA/pod labels; namespace-label KSM series live; no pod template rollout.

- [x] **Step 1: Branch from latest `origin/main` and verify preconditions.**

```bash
git fetch origin
git worktree add .worktrees/istio-phase2-immich-namespace -b feat/istio-phase2-immich-namespace origin/main
cd .worktrees/istio-phase2-immich-namespace
test -f docs/superpowers/specs/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces-design.md
test -f docs/superpowers/plans/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces.md
kubectl config current-context
kubectl -n argocd get application immich -o jsonpath='{.status.sync.status}{"\t"}{.status.health.status}{"\n"}'
kubectl get ns immich -o json | jq -r '.metadata.labels["istio.io/dataplane-mode"] // "none"'
kubectl -n immich get pods -o json | jq -r '.items[] | [.metadata.name,.metadata.uid,.status.phase,.spec.serviceAccountName,(.metadata.labels["istio.io/dataplane-mode"]//"-"),(.metadata.annotations["ambient.istio.io/redirection"]//"missing")] | @tsv' | sort | tee /tmp/phase2-immich-pods-before.tsv
kubectl get authorizationpolicy -A -o json | jq '[.items[] | select(.spec.rules[]?.from[]?.source.ipBlocks != null)] | length'
kubectl -n immich get networkpolicy -o json | jq '.items | length'
```

Expected: branch created; context `kubernetes-admin@kubernetes`; `immich` Synced/Healthy; namespace has no ambient label; all five pods Running, ambient, `redirection=enabled`, expected SAs; zero live source `ipBlocks`; zero `immich` NetworkPolicies. If any precondition differs, stop and report.

- [x] **Step 2: Add the namespace label.**

In `immich/namespace.immich.yaml`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  labels:
    istio.io/dataplane-mode: ambient
    kubernetes.io/metadata.name: immich
  name: immich
```

Preserve `kubernetes.io/metadata.name` and all other metadata.

- [x] **Step 3: Assert, validate, commit, and open the PR.**

```bash
set -euo pipefail
test "$(yq -r '.metadata.labels["istio.io/dataplane-mode"]' immich/namespace.immich.yaml)" = ambient
test "$(yq -r '.metadata.labels["kubernetes.io/metadata.name"]' immich/namespace.immich.yaml)" = immich
git add immich/namespace.immich.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "feat(istio): label immich namespace for ambient capture"
git push -u origin feat/istio-phase2-immich-namespace
gh pr create --base main --head feat/istio-phase2-immich-namespace \
  --title "feat(istio): label immich namespace for ambient capture" \
  --body "Phase 2 namespace switch for immich (label-only; pod labels retained until the follow-up cleanup PR). Spec: docs/superpowers/specs/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces-design.md; Plan: docs/superpowers/plans/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces.md Task 1"
```

Expected: namespace label assertions pass; validators pass; PR opened. Wait for merge, ArgoCD `immich` (and root) Synced/Healthy at the merge revision, then run Step 4.

- [x] **Step 4: Post-merge live verification.**

```bash
kubectl get ns immich -o json | jq -r '.metadata.labels["istio.io/dataplane-mode"]'
kubectl -n immich get pods -o json | jq -r '.items[] | [.metadata.name,.metadata.uid,.status.phase,.spec.serviceAccountName,(.metadata.labels["istio.io/dataplane-mode"]//"-"),(.metadata.annotations["ambient.istio.io/redirection"]//"missing"),(.metadata.annotations["cni.projectcalico.org/allowedSourcePrefixes"]//"none")] | @tsv' | sort | tee /tmp/phase2-immich-pods-after.tsv
diff -u /tmp/phase2-immich-pods-before.tsv <(cut -f1-6 /tmp/phase2-immich-pods-after.tsv)
# Confirm every pod is still captured; redirection enabled; no allowedSourcePrefixes; no pod UID changed.
```

Run Common verification recipes for namespace labels, both Prometheus replicas' KSM namespace count (now includes `immich`), capture-alert `ALERTS`, in-scope targets (still 20/20; baseline target identities preserved), ztunnel identity dump (five `immich` HBONE workloads), direct `immich.apps.somemissing.info/api/server/ping`, and ztunnel capacity. Verify namespace label is live before Task 2. Check VolSync mover status: `kubectl -n immich get replicationsource,jobs,pods`; if a scheduled mover runs in the window, confirm it is captured and completes; otherwise record "no mover run in task window; next scheduled run pending verification" and carry it to Task 12 (do not claim mover capture verified without an observation).

Expected: five pods unchanged/captured; namespace label ambient; KSM namespace series present on both replicas; `IstioPodNotCaptured` 0 and rule healthy; in-scope targets all up; `immich.apps.somemissing.info` LAN ping succeeds; no new ztunnel denies or capacity threshold breach.

- [x] **Step 5: Rollback.**

Revert the namespace label PR only. Wait for ArgoCD sync; because all five pods still carry their pod-level ambient labels, they remain captured and the namespace label removal only removes namespace-level intent. Verify pods still captured and `IstioPodNotCaptured` 0. Do not proceed to Task 2 cleanup until this rollback path is understood. If rollback happens after Task 2 has removed pod labels, restore pod labels first (revert Task 2), verify capture, then remove the namespace label.

**Completion gate:** PR merged; ArgoCD `immich`/root Synced/Healthy; namespace label live; all five pods captured with unchanged UIDs; KSM namespace-label branch and mesh alerts verified on both replicas; targets/LAN/capacity pass; rollback instructions recorded.

---

### Task 2: Remove Immich pod-level ambient labels

**Files:**
- Modify: `immich/application.immich.yaml`
- Modify: `immich/cluster.immich.yaml`

**Interfaces:**
- Consumes: Task 1 namespace label live and verified; five ambient `immich` pods; CNPG `immich/immich` healthy/readyInstances 2 with inherited pod labels and stable UIDs; chart values root `controllers.main.pod.labels` containing only the ambient label; no CNPG restart annotation.
- Produces: desired manifests without pod-level ambient labels; `immich-server`, `immich-machine-learning`, `immich-valkey` roll once under the namespace label; `immich-1`/`immich-2` remain healthy and may retain live inherited labels; APs/policies unchanged; `NetworkPolicy` none.

- [x] **Step 1: Branch from latest `origin/main` and capture the pre-change baseline.**

```bash
git fetch origin
git worktree add .worktrees/istio-phase2-immich-cleanup -b chore/istio-phase2-immich-pod-labels origin/main
cd .worktrees/istio-phase2-immich-cleanup
kubectl config current-context
kubectl -n argocd get application immich -o jsonpath='{.status.sync.status}{"\t"}{.status.health.status}{"\n"}'
kubectl -n argocd get application immich-app -o jsonpath='{.status.sync.status}{"\t"}{.status.health.status}{"\n"}'
kubectl -n immich get pods -o json | jq -r '.items[] | [.metadata.name,.metadata.uid,.spec.serviceAccountName,(.metadata.labels["istio.io/dataplane-mode"]//"-"),(.metadata.annotations["ambient.istio.io/redirection"]//"missing")] | @tsv' | sort | tee /tmp/phase2-immich-cleanup-before.tsv
kubectl -n immich get cluster immich -o json | jq -r '[.status.phase,.status.readyInstances,.status.currentPrimary] | @tsv'
kubectl -n monitoring port-forward pod/prometheus-prom-kp-prometheus-0 19090:9090 >/tmp/prom-pf.log 2>&1 & PF=$!; trap 'kill "$PF" 2>/dev/null || true; rm -f /tmp/prom-pf.log' EXIT
sleep 1
curl -fsS http://127.0.0.1:19090/api/v1/targets | jq -r '.data.activeTargets[] | select(.labels.namespace=="immich") | [.labels.job,.labels.pod,.health] | @tsv' | sort
kill "$PF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/prom-pf.log
```

Expected: namespace label ambient; `immich` and `immich-app` Synced/Healthy; five pods captured; Cluster healthy/readyInstances 2; four `immich` activeTarget rows (2 Postgres replicas + 2 `immich-server` endpoint rows) all up; re-derive the target identity set rather than hard-coding counts. Stop if preconditions fail. Schedule this task for a low-activity maintenance window because `immich-server` and `immich-machine-learning` use `strategy: Recreate` and will briefly go down during the rollout.

- [x] **Step 2: Remove the chart pod label and CNPG inherited label from manifests.**

In `immich/application.immich.yaml`, remove the
`controllers.main.pod.labels.istio.io/dataplane-mode: ambient` entry (and its
ambient comment), leaving `strategy: Recreate` and the pod `securityContext`:

```yaml
        controllers:
          main:
            strategy: Recreate
            pod:
              # Namespace immich carries the ambient label; no per-pod ambient
              # label is needed for server, machine-learning, or valkey, and
              # removing it avoids chart upgrades silently dropping intent.
              securityContext:
                seccompProfile:
                  type: RuntimeDefault
```

In `immich/cluster.immich.yaml`, remove the
`spec.inheritedMetadata.labels.istio.io/dataplane-mode: ambient` block and
replace its comment with a note that namespace labeling provides capture and
fresh pods do not need the inherited label. Keep the `Cluster` `name`,
`enablePDB`, storage, backup, database, and other fields unchanged.

- [x] **Step 3: Assert, validate, commit, and open the PR.**

```bash
set -euo pipefail
test -z "$(yq ea 'select(.kind=="Application") | .spec.source.helm.valuesObject.controllers.main.pod.labels["istio.io/dataplane-mode"] // ""' immich/application.immich.yaml)"
test -z "$(yq ea 'select(.kind=="Cluster" and .metadata.name=="immich") | .spec.inheritedMetadata.labels["istio.io/dataplane-mode"] // ""' immich/cluster.immich.yaml)"
git add immich/application.immich.yaml immich/cluster.immich.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
set +e
sh .ci/validate-helm.sh > /tmp/phase2-helm-task2.log 2>&1
HELM_RC=$?
set -e
if [ "$HELM_RC" -ne 0 ]; then
  tail -80 /tmp/phase2-helm-task2.log
  grep -q 'immich/application.immich.yaml' /tmp/phase2-helm-task2.log || false
  # Only proceed if this is the known pre-existing local Helm 3.14.3 immich external-schema failure; otherwise stop.
fi
if [ "$HELM_RC" -eq 0 ]; then
git commit -m "chore(istio): remove Immich pod-level ambient labels"
else
SKIP=helm-validate git commit -m "chore(istio): remove Immich pod-level ambient labels"
fi
git push -u origin chore/istio-phase2-immich-pod-labels
gh pr create --base main --head chore/istio-phase2-immich-pod-labels \
  --title "chore(istio): remove Immich pod-level ambient labels" \
  --body "Removes per-pod ambient labels from the Immich chart values and CNPG inheritedMetadata now that Namespace/immich is labeled ambient. Namespace label keeps namespace workloads captured through rollouts; no policy/SA changes. Spec/Plan: docs/superpowers/{specs,plans}/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces*"
```

Expected: both label assertions empty; `validate.sh`/`validate-pluto.sh` pass; `validate-helm.sh` passes or aborts on the documented local Helm 3.14.3 immich case (record the log; note local coverage stops at that abort; CI `validate-helm` must pass before merge and is authoritative); PR opened. Wait for merge, ArgoCD `immich` and `immich-app` Synced/Healthy at the merge revision, and the three Deployment rollouts to complete. Expect brief Immich downtime from the Recreate strategy.

- [x] **Step 4: Post-merge live verification.**

```bash
kubectl -n argocd get application immich immich-app -o json | jq -r '.items[] | [.metadata.name,.status.sync.status,.status.health.status] | @tsv'
kubectl -n argocd get application immich -o json | jq -r '.status.sync.revision' # must equal merged Git commit
kubectl -n argocd get application immich-app -o json | jq -r '[.spec.source.targetRevision,.status.sync.revision,.status.sync.status,.status.health.status] | @tsv' # chart 0.14.0
kubectl -n immich get deploy immich-server immich-machine-learning immich-valkey -o json | jq -r '.items[] | [.metadata.name,(.spec.template.metadata.labels["istio.io/dataplane-mode"]//"-")] | @tsv'
kubectl -n immich rollout status deploy/immich-server --timeout=10m
kubectl -n immich rollout status deploy/immich-machine-learning --timeout=10m
kubectl -n immich rollout status deploy/immich-valkey --timeout=10m
kubectl -n immich get pods -o json | jq -r '.items[] | [.metadata.name,.metadata.uid,.spec.serviceAccountName,(.metadata.labels["istio.io/dataplane-mode"]//"-"),(.metadata.annotations["ambient.istio.io/redirection"]//"missing"),(.metadata.annotations["cni.projectcalico.org/allowedSourcePrefixes"]//"none")] | @tsv' | sort | tee /tmp/phase2-immich-cleanup-after.tsv
kubectl -n immich get cluster immich -o json | jq -r '[.status.phase,.status.readyInstances,.status.currentPrimary] | @tsv'
```

Run Common recipes: expected Running set/KSM annotation UID diff, both-replica KSM namespace/alert checks, in-scope targets (all `immich` targets up), ztunnel dump (all five HBONE), direct LAN `immich.apps.somemissing.info/api/server/ping`, flows (Envoy→server, server→ML/valkey/Postgres, Prometheus scrape), and capacity. Verify `immich-1`/`immich-2` UIDs are unchanged and CNPG remains healthy; their live pod label may remain until natural recreation (do not force a database restart solely for the redundant label). Verify manifest grep has no Immich ambient pod label; `kubectl get pods -n immich` still shows captured via namespace. Check `NetworkPolicy` count still zero.

Expected: `immich` parent Synced/Healthy at the merged Git revision; `immich-app` Synced/Healthy at chart target/revision `0.14.0` with desired values and rendered Deployment templates carrying no ambient pod label; three deployment pods have new UIDs and are captured via namespace (no pod ambient label); CNPG pods remain healthy, same UIDs, still captured via namespace (residual pod label allowed); all `immich` target identities (baseline four activeTarget rows: 2 Postgres + 2 `immich-server`) remain up; LAN health OK; no Phase 2 alerts; `IstioPolicyDenials` 0; ztunnel capacity below thresholds.

- [x] **Step 5: Rollback.**

Revert this PR: chart pod labels return and trigger Deployment rollouts; CNPG inherited metadata returns (no automatic CNPG rollout; existing CNPG pods are already captured by namespace and retain/restore metadata as CNPG reconciles). Wait for rollouts and verify capture via namespace or restored pod labels; keep Namespace/immich ambient label. Do not remove the namespace label until pod labels are verified live. No policy/SA change is involved.

**Completion gate:** PR merged; both Apps Synced/Healthy; chart pods rolled and captured via namespace; CNPG healthy/stable UIDs; targets/LAN/alerts/capacity pass; desired manifests contain no Immich ambient pod labels; rollback recorded.

---

### Task 3: Label the `thanos` namespace for ambient capture

**Files:**
- Modify: `namespace.thanos.yaml`

**Interfaces:**
- Consumes: root Application `vmubtkube-a` and `thanos`/memcached Apps Synced/Healthy; 15 ambient `thanos` pods with pod labels and expected SAs; zero source `ipBlocks`; 8 principal-only APs in `thanos` including `thanos-query-allow` from-less `9090`; no `thanos` NetworkPolicies.
- Produces: `Namespace/thanos` labeled `istio.io/dataplane-mode: ambient`; all 15 pods remain captured with unchanged UIDs/templates; namespace-label KSM series live; no policy/template rollout.

- [x] **Step 1: Branch from latest `origin/main` and verify preconditions.**

```bash
git fetch origin
git worktree add .worktrees/istio-phase2-thanos-namespace -b feat/istio-phase2-thanos-namespace origin/main
cd .worktrees/istio-phase2-thanos-namespace
kubectl config current-context
kubectl -n argocd get application vmubtkube-a thanos thanos-bucket-memcached thanos-index-memcached -o json | jq -r '.items[] | [.metadata.name,.status.sync.status,.status.health.status] | @tsv'
kubectl get ns thanos -o json | jq -r '.metadata.labels["istio.io/dataplane-mode"] // "none"'
kubectl -n thanos get pods -o json | jq -r '.items[] | [.metadata.name,.metadata.uid,.status.phase,.spec.serviceAccountName,(.metadata.labels["istio.io/dataplane-mode"]//"-"),(.metadata.annotations["ambient.istio.io/redirection"]//"missing")] | @tsv' | sort | tee /tmp/phase2-thanos-pods-before.tsv
kubectl -n thanos get authorizationpolicy thanos-query-allow -o json | jq -r '.spec.rules[] | [(.from[0].source.principals//[]|join(",")), ((.to[0].operation.ports//[])|join(","))] | @tsv'
kubectl -n thanos get authorizationpolicy thanos-receive-router-allow -o json | jq -r '.spec.rules[] | [(.from[0].source.principals//[]|join(",")), ((.to[0].operation.ports//[])|join(","))] | @tsv'
```

Expected: root and three Thanos/memcached Apps Synced/Healthy; namespace has no ambient label; 15 Running captured pods (2 query, 2 router, 1 controller, 2 store, 1 compact, 5 ingestors, 2 memcached) with expected SAs; query AP includes a from-less `9090` rule; router AP is principal-only; no `ipBlock`. Stop if any precondition differs.

- [x] **Step 2: Add the namespace label.**

In `namespace.thanos.yaml`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  labels:
    istio.io/dataplane-mode: ambient
    kubernetes.io/metadata.name: thanos
  name: thanos
```

- [x] **Step 3: Assert, validate, commit, and open the PR.**

```bash
set -euo pipefail
test "$(yq -r '.metadata.labels["istio.io/dataplane-mode"]' namespace.thanos.yaml)" = ambient
test "$(yq -r '.metadata.labels["kubernetes.io/metadata.name"]' namespace.thanos.yaml)" = thanos
git add namespace.thanos.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "feat(istio): label thanos namespace for ambient capture"
git push -u origin feat/istio-phase2-thanos-namespace
gh pr create --base main --head feat/istio-phase2-thanos-namespace \
  --title "feat(istio): label thanos namespace for ambient capture" \
  --body "Phase 2 namespace switch for thanos (label-only; pod labels retained until follow-up cleanup PRs). Spec: docs/superpowers/specs/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces-design.md; Plan: docs/superpowers/plans/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces.md Task 3"
```

Expected: assertions/validators pass; PR opened; wait for merge and ArgoCD root `vmubtkube-a` and `thanos` Synced/Healthy at merge revision.

- [x] **Step 4: Post-merge live verification.**

```bash
kubectl get ns thanos -o json | jq -r '.metadata.labels["istio.io/dataplane-mode"]'
kubectl -n thanos get pods -o json | jq -r '.items[] | [.metadata.name,.metadata.uid,.status.phase,.spec.serviceAccountName,(.metadata.labels["istio.io/dataplane-mode"]//"-"),(.metadata.annotations["ambient.istio.io/redirection"]//"missing"),(.metadata.annotations["cni.projectcalico.org/allowedSourcePrefixes"]//"none")] | @tsv' | sort | tee /tmp/phase2-thanos-pods-after.tsv
diff -u /tmp/phase2-thanos-pods-before.tsv <(cut -f1-6 /tmp/phase2-thanos-pods-after.tsv)
```

Run Common recipes: namespace count includes `thanos`; both replicas KSM/alert; in-scope targets (20/20 baseline; all Thanos targets up); ztunnel dump (15 Thanos HBONE workloads, expected SAs); direct LAN `thanos-query` readiness; query AP still from-less `9090` and router principal-only; remote write/tenant freshness; capacity. Verify pod UIDs unchanged (namespace label does not restart pods). `NetworkPolicy` count in thanos remains zero.

Expected: namespace ambient; all 15 pods captured with unchanged UIDs; KSM namespace series present on both replicas; `IstioPodNotCaptured`/`IstioPolicyDenials` 0; targets/LAN/tenancy pass; no capacity threshold breach.

- [x] **Step 5: Rollback.**

Revert the namespace label PR only. All 15 pods still have their pod labels, so they remain captured; verify and keep the namespace label removed. If rollback occurs after any Task 4–6 cleanup, restore the removed pod labels first, verify capture, then remove the namespace label.

**Completion gate:** PR merged; ArgoCD root/`thanos` Synced/Healthy; namespace label live; 15 pods captured with unchanged UIDs; KSM/alert/target/LAN/tenant checks pass; capacity recorded; rollback recorded.

---

### Task 4: Remove Thanos memcached pod-level ambient labels

**Files:**
- Modify: `application.thanos-caching-bucket.yaml`
- Modify: `application.thanos-index-cache.yaml`

**Interfaces:**
- Consumes: Task 3 namespace label verified; both memcached Deployments each with one ambient pod using existing chart SAs and `automountServiceAccountToken: false`; two memcached metrics targets up; store cache traffic healthy.
- Produces: `valuesObject.podLabels` ambient removed from both root-level Application manifests; both memcached Deployments roll under the namespace label; no ServiceAccount/chart version/policy/ServiceAccount change.

- [x] **Step 1: Branch from latest `origin/main` and verify preconditions.**

```bash
git fetch origin
git worktree add .worktrees/istio-phase2-thanos-memcached-cleanup -b chore/istio-phase2-thanos-memcached-pod-labels origin/main
cd .worktrees/istio-phase2-thanos-memcached-cleanup
kubectl config current-context
kubectl get ns thanos -o json | jq -r '.metadata.labels["istio.io/dataplane-mode"]'
kubectl -n argocd get application thanos-bucket-memcached thanos-index-memcached -o json | jq -r '.items[] | [.metadata.name,.status.sync.status,.status.health.status] | @tsv'
kubectl -n thanos get pods -l app.kubernetes.io/name=memcached -o json | jq -r '.items[] | [.metadata.name,.metadata.uid,.spec.serviceAccountName,(.metadata.labels["istio.io/dataplane-mode"]//"-"),(.metadata.annotations["ambient.istio.io/redirection"]//"missing")] | @tsv' | sort
kubectl -n thanos get pods -l app.kubernetes.io/name=thanos-store -o json | jq -r '.items[] | [.metadata.name,.metadata.labels["istio.io/dataplane-mode"]//"-",.metadata.annotations["ambient.istio.io/redirection"]//"missing"] | @tsv' | tee /tmp/phase2-thanos-store-before.tsv
test -s /tmp/phase2-thanos-store-before.tsv
```

Expected: `thanos` namespace ambient; both memcached Apps Synced/Healthy; exactly one ambient/captured pod per memcached cache with SAs `caching-bucket-memcached`/`index-cache-memcached`; store pods captured. Stop if not.

- [x] **Step 2: Remove `podLabels` from both memcached Application values.**

In each of `application.thanos-caching-bucket.yaml` and
`application.thanos-index-cache.yaml`, delete the top-level
`valuesObject.podLabels` block containing only
`istio.io/dataplane-mode: ambient`. Preserve chart version, release name,
resources, PDB, metrics, service accounts, and all other values. Add/update a brief comment that namespace `thanos`
provides ambient intent.

- [x] **Step 3: Assert, validate, commit, and open the PR.**

```bash
set -euo pipefail
test -z "$(yq -r '.spec.source.helm.valuesObject.podLabels["istio.io/dataplane-mode"] // ""' application.thanos-caching-bucket.yaml)"
test -z "$(yq -r '.spec.source.helm.valuesObject.podLabels["istio.io/dataplane-mode"] // ""' application.thanos-index-cache.yaml)"
git add application.thanos-caching-bucket.yaml application.thanos-index-cache.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
set +e
sh .ci/validate-helm.sh > /tmp/phase2-helm-task4.log 2>&1
HELM_RC=$?
set -e
if [ "$HELM_RC" -ne 0 ]; then
  tail -80 /tmp/phase2-helm-task4.log
  grep -q 'immich/application.immich.yaml' /tmp/phase2-helm-task4.log || false
  # Only proceed if this is the known pre-existing local Helm 3.14.3 immich external-schema failure; otherwise stop.
fi
if [ "$HELM_RC" -eq 0 ]; then
git commit -m "chore(istio): remove Thanos memcached pod ambient labels"
else
SKIP=helm-validate git commit -m "chore(istio): remove Thanos memcached pod ambient labels"
fi
git push -u origin chore/istio-phase2-thanos-memcached-pod-labels
gh pr create --base main --head chore/istio-phase2-thanos-memcached-pod-labels \
  --title "chore(istio): remove Thanos memcached pod ambient labels" \
  --body "Removes chart podLabels ambient from both Thanos memcached Applications; Namespace/thanos keeps them captured. Rollout batch 1 of Thanos pod-label cleanup. Spec/Plan: docs/superpowers/{specs,plans}/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces*"
```

Expected: assertions/`validate.sh`/`validate-pluto.sh` pass; `validate-helm.sh` passes or aborts on the documented local Helm 3.14.3 immich case (record the log; local coverage stops at that abort; CI `validate-helm` must pass before merge); PR opened; wait for merge, ArgoCD root, `thanos-bucket-memcached`, `thanos-index-memcached`, and `thanos` Synced/Healthy, and both memcached Deployments rollout complete.

- [x] **Step 4: Post-merge live verification.**

```bash
kubectl -n argocd get application thanos-bucket-memcached thanos-index-memcached thanos -o json | jq -r '.items[] | [.metadata.name,.status.sync.status,.status.health.status] | @tsv'
kubectl -n thanos rollout status deploy/caching-bucket-memcached --timeout=10m
kubectl -n thanos rollout status deploy/index-cache-memcached --timeout=10m
kubectl -n thanos get pods -l app.kubernetes.io/name=memcached -o json | jq -r '.items[] | [.metadata.name,.metadata.uid,.spec.serviceAccountName,(.metadata.labels["istio.io/dataplane-mode"]//"-"),(.metadata.annotations["ambient.istio.io/redirection"]//"missing"),(.metadata.annotations["cni.projectcalico.org/allowedSourcePrefixes"]//"none")] | @tsv' | sort
```

Run Common recipes: expected running/KSM UID diff; both-replica KSM/alert checks; targets (both memcached metrics targets up, in-scope targets all up; compare target identities with baseline); ztunnel dump (memcached pods still HBONE, existing SAs); store cache hit/requests counters (Phase 1 plan queries or representative store metrics) and no cache errors; Thanos tenants fresh/no warnings using the `dedup=false` query parameter; LAN query readiness; capacity. Confirm chart SAs/automount unchanged, no policy/NP diff.

Expected: both memcached Deployments rolled, new pods captured via namespace with no pod ambient label; both memcached targets `up==1`; store→memcached traffic and cache hits healthy; alerts quiet; capacity below thresholds.

- [x] **Step 5: Rollback.**

Revert the PR to restore `podLabels`; both memcached Deployments roll and are captured by restored pod labels (namespace label remains). Verify targets/store cache; no SA/policy changes.

**Completion gate:** PR merged; Apps Synced/Healthy; memcached pods rolled/captured via namespace; targets/cache/tenant/alerts/capacity verified; rollback recorded.

---

### Task 5: Remove Thanos query, router, and controller pod-level ambient labels

**Files:**
- Modify: `thanos/thanos-query-deployment.yaml`
- Modify: `thanos/thanos-receive-router-deployment.yaml`
- Modify: `thanos/thanos-receive-controller-deploy.yaml`

**Interfaces:**
- Consumes: Task 3 namespace label; Task 4 memcached cleanup complete; query (2), receive-router (2), receive-controller (1) ambient pods with existing SAs/automount settings, PDBs (`thanos-query`, `thanos-receive-router`), and query from-less `9090`/router principal-only policies.
- Produces: ambient pod-template label removed from these three Deployments; only these three workloads roll under the namespace label; policies, services, HPAs, PDBs, SAs, ports unchanged.

- [x] **Step 1: Branch from latest `origin/main` and capture baseline.**

```bash
git fetch origin
git worktree add .worktrees/istio-phase2-thanos-serving-cleanup -b chore/istio-phase2-thanos-serving-pod-labels origin/main
cd .worktrees/istio-phase2-thanos-serving-cleanup
kubectl config current-context
kubectl -n argocd get application thanos -o jsonpath='{.status.sync.status}{"\t"}{.status.health.status}{"\n"}'
kubectl -n thanos get deploy thanos-query thanos-receive-router thanos-receive-controller -o json | jq -r '.items[] | [.metadata.name,.status.readyReplicas,.status.replicas,.spec.template.metadata.labels["istio.io/dataplane-mode"]] | @tsv'
kubectl -n thanos get hpa -o json | jq -r '.items[] | [.metadata.name,.spec.minReplicas,.spec.maxReplicas,.status.currentReplicas] | @tsv'
kubectl -n thanos get pdb -o json | jq -r '.items[] | [.metadata.name,.spec.minAvailable,.spec.maxUnavailable] | @tsv'
```

Expected: `thanos` Synced/Healthy; 2 query, 2 router, 1 controller ready and pod-label ambient; HPAs/PDBs present; no policies changed. Stop if not.

- [x] **Step 2: Remove the ambient pod-template label from each manifest.**

Delete only the `istio.io/dataplane-mode: ambient` key from `spec.template.metadata.labels` in:
- `thanos/thanos-query-deployment.yaml`
- `thanos/thanos-receive-router-deployment.yaml`
- `thanos/thanos-receive-controller-deploy.yaml`

Keep all other labels/annotations, `serviceAccountName`/`serviceAccount`, `automountServiceAccountToken`, ports, probes, HPA/PDB, and container specs unchanged. Update any nearby stale comment if present.

- [x] **Step 3: Assert, validate, commit, and open the PR.**

```bash
set -euo pipefail
for f in thanos/thanos-query-deployment.yaml thanos/thanos-receive-router-deployment.yaml thanos/thanos-receive-controller-deploy.yaml; do
  test -z "$(yq -r '.spec.template.metadata.labels["istio.io/dataplane-mode"] // ""' "$f")"
done
test "$(yq -r '.spec.template.spec.serviceAccountName' thanos/thanos-query-deployment.yaml)" = thanos-query
test "$(yq -r '.spec.template.spec.serviceAccountName' thanos/thanos-receive-router-deployment.yaml)" = thanos-receive-router
git add thanos/thanos-query-deployment.yaml thanos/thanos-receive-router-deployment.yaml thanos/thanos-receive-controller-deploy.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "chore(istio): remove Thanos serving pod ambient labels"
git push -u origin chore/istio-phase2-thanos-serving-pod-labels
gh pr create --base main --head chore/istio-phase2-thanos-serving-pod-labels \
  --title "chore(istio): remove Thanos serving pod ambient labels" \
  --body "Removes pod-template ambient labels from Thanos query, receive-router, and receive-controller; Namespace/thanos keeps them captured. Rollout batch 2 of Thanos pod-label cleanup. Spec/Plan: docs/superpowers/{specs,plans}/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces*"
```

Expected: assertions/validators pass; PR opened; wait for merge, `thanos` Synced/Healthy, and the three Deployment rollouts complete.

- [x] **Step 4: Post-merge live verification.**

```bash
kubectl -n argocd get application thanos -o jsonpath='{.status.sync.status}{"\t"}{.status.health.status}{"\n"}'
kubectl -n thanos rollout status deploy/thanos-query --timeout=10m
kubectl -n thanos rollout status deploy/thanos-receive-router --timeout=10m
kubectl -n thanos rollout status deploy/thanos-receive-controller --timeout=10m
kubectl -n thanos get pods -l app.kubernetes.io/name=thanos-query -o json | jq -r '.items[] | [.metadata.name,.metadata.uid,.metadata.labels["istio.io/dataplane-mode"]//"-",.metadata.annotations["ambient.istio.io/redirection"]//"missing"] | @tsv'
kubectl -n thanos get pods -l app.kubernetes.io/component=thanos-receive-router -o json | jq -r '.items[] | [.metadata.name,.metadata.uid,.metadata.labels["istio.io/dataplane-mode"]//"-",.metadata.annotations["ambient.istio.io/redirection"]//"missing"] | @tsv'
```

Run Common recipes: expected/KSM UID diff; both-replica KSM/alert checks; targets (query/router/controller up; in-scope all up; derive target identities from baseline); ztunnel dump (all three Deployments HBONE with expected SAs); Thanos tenant freshness/no warnings using the `dedup=false` query parameter; trace-connector remote-write/query/log check (record idle if no agent traffic); `thanos-query` LAN `9090` readiness; router remote-write health; ztunnel allowed logs for router/query flows; capacity. Verify query AP still has from-less `9090`, router AP principal-only, PDBs/HPAs unchanged, no other Deployment rolled.

Expected: three Deployments rolled; new pods captured via namespace without pod ambient labels; 5 target rows (2 query, 2 router, 1 controller) up; remote write/query/controller healthy; alerts quiet; capacity below thresholds.

- [x] **Step 5: Rollback.**

Revert this PR; the three Deployments roll with pod labels restored while namespace label remains. Verify target/hpa/pdb and remote-write/query health.

**Completion gate:** PR merged; `thanos` Synced/Healthy; query/router/controller rolled/captured via namespace; targets/remote-write/tenancy/LAN/alerts/capacity verified; rollback recorded.

---

### Task 6: Remove Thanos store, compact, and ingestor pod-level ambient labels

**Files:**
- Modify: `thanos/thanos-store-statefulSet.yaml`
- Modify: `thanos/thanos-compact-statefulSet.yaml`
- Modify: `thanos/thanos-receive-ingestor-default-statefulSet.yaml`

**Interfaces:**
- Consumes: Task 3 namespace label; Tasks 4–5 complete; store 2, compact 1, ingestor 5 ambient pods with existing SAs/automount bindings, PDBs (`thanos-store`, `thanos-receive-ingestor-default`), and principal-only APs.
- Produces: ambient pod-template label removed from these three StatefulSets; these workloads roll under the namespace label; policies, storage, SAs, PDBs, services unchanged.

- [x] **Step 1: Branch from latest `origin/main` and capture baseline.**

```bash
git fetch origin
git worktree add .worktrees/istio-phase2-thanos-storage-cleanup -b chore/istio-phase2-thanos-storage-pod-labels origin/main
cd .worktrees/istio-phase2-thanos-storage-cleanup
kubectl config current-context
kubectl -n argocd get application thanos -o jsonpath='{.status.sync.status}{"\t"}{.status.health.status}{"\n"}'
kubectl -n thanos get sts thanos-store thanos-compact thanos-receive-ingestor-default -o json | jq -r '.items[] | [.metadata.name,.status.readyReplicas,.status.replicas,.spec.template.metadata.labels["istio.io/dataplane-mode"]] | @tsv'
kubectl -n thanos get pdb thanos-store thanos-receive-ingestor-default -o json | jq -r '.items[] | [.metadata.name,.spec.minAvailable,.spec.maxUnavailable] | @tsv'
kubectl -n monitoring port-forward pod/prometheus-prom-kp-prometheus-0 19090:9090 >/tmp/prom-pf.log 2>&1 & PF=$!; trap 'kill "$PF" 2>/dev/null || true; rm -f /tmp/prom-pf.log' EXIT
sleep 1
curl -fsS http://127.0.0.1:19090/api/v1/targets | jq -r '.data.activeTargets[] | select(.labels.namespace=="thanos" and (.labels.job|test("store|compact|ingestor"))) | [.labels.job,.labels.pod,.health] | @tsv' | sort
kill "$PF" 2>/dev/null || true; trap - EXIT; rm -f /tmp/prom-pf.log
```

Expected: `thanos` Synced/Healthy; store 2/2, compact 1/1, ingestor 5/5 ready with pod-label ambient; PDBs present; all store/compact/ingestor targets up. Stop if not.

- [x] **Step 2: Remove the ambient pod-template label from each StatefulSet manifest.**

Delete only the `istio.io/dataplane-mode: ambient` key from `spec.template.metadata.labels` in:
- `thanos/thanos-store-statefulSet.yaml`
- `thanos/thanos-compact-statefulSet.yaml`
- `thanos/thanos-receive-ingestor-default-statefulSet.yaml`

Preserve all other labels, `serviceAccountName`, `automountServiceAccountToken`, volumes, probes, PDB, HPA, and storage specs. Do not change `podManagementPolicy` or strategy.

- [x] **Step 3: Assert, validate, commit, and open the PR.**

```bash
set -euo pipefail
for f in thanos/thanos-store-statefulSet.yaml thanos/thanos-compact-statefulSet.yaml thanos/thanos-receive-ingestor-default-statefulSet.yaml; do
  test -z "$(yq -r '.spec.template.metadata.labels["istio.io/dataplane-mode"] // ""' "$f")"
done
test "$(yq -r '.spec.template.spec.serviceAccountName' thanos/thanos-store-statefulSet.yaml)" = thanos-store
test "$(yq -r '.spec.template.spec.serviceAccountName' thanos/thanos-receive-ingestor-default-statefulSet.yaml)" = thanos-receive-ingestor
git add thanos/thanos-store-statefulSet.yaml thanos/thanos-compact-statefulSet.yaml thanos/thanos-receive-ingestor-default-statefulSet.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "chore(istio): remove Thanos storage pod ambient labels"
git push -u origin chore/istio-phase2-thanos-storage-pod-labels
gh pr create --base main --head chore/istio-phase2-thanos-storage-pod-labels \
  --title "chore(istio): remove Thanos storage pod ambient labels" \
  --body "Removes pod-template ambient labels from Thanos store, compact, and receive-ingestor StatefulSets; Namespace/thanos keeps them captured. Rollout batch 3 of Thanos pod-label cleanup. Spec/Plan: docs/superpowers/{specs,plans}/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces*"
```

Expected: assertions/validators pass; PR opened; wait for merge, `thanos` Synced/Healthy, and all three StatefulSet rollouts complete (potentially sequential; allow generous timeout).

- [x] **Step 4: Post-merge live verification.**

```bash
kubectl -n argocd get application thanos -o jsonpath='{.status.sync.status}{"\t"}{.status.health.status}{"\n"}'
kubectl -n thanos rollout status statefulset/thanos-store --timeout=30m
kubectl -n thanos rollout status statefulset/thanos-compact --timeout=30m
# Both thanos-store (2) and thanos-receive-ingestor-default (5) use
# podManagementPolicy: Parallel, so all replicas may terminate concurrently
# during the rolling update. Only the ingestors have
# terminationGracePeriodSeconds: 900 (store has 120). Allow 90m for ingestors;
# monitor remote-write queue/drop counters and Thanos tenant freshness during
# and after the window. If the timeout expires, inspect pod deletion/termination
# progress and keep watching; do not roll back solely because rollout status
# timed out while pods are advancing.
kubectl -n thanos rollout status statefulset/thanos-receive-ingestor-default --timeout=90m
kubectl -n thanos get sts thanos-store thanos-compact thanos-receive-ingestor-default -o json | jq -r '.items[] | [.metadata.name,.status.readyReplicas,.status.replicas,.spec.template.metadata.labels["istio.io/dataplane-mode"]//"-"] | @tsv'
kubectl -n thanos get pods -o json | jq -r '.items[] | select(.metadata.name|test("thanos-store|thanos-compact|thanos-receive-ingestor")) | [.metadata.name,.metadata.uid,.metadata.labels["istio.io/dataplane-mode"]//"-",.metadata.annotations["ambient.istio.io/redirection"]//"missing"] | @tsv' | sort
```

Run Common recipes: expected/KSM UID diff; both-replica KSM/alerts; in-scope targets (store 2, compact 1, ingestors 5 all up; query/router/controller/memcached still up; derive target identities from baseline); ztunnel dump (all 8 Thanos workloads HBONE); Thanos tenants (`vmubtkube-a` and `ext`) fresh/no warnings with the `dedup=false` query parameter and both writers; trace-connector remote-write/query/log check (record idle if no agent traffic); historical instant query; store cache hit/requests and compact health; router/ingestor remote-write continuity; query LAN readiness; capacity. Check `NetworkPolicy` count zero, PDBs unchanged, and no other workloads rolled. Verify manifest grep has no ambient pod label in `thanos/` or the memcached Application values.

Expected: all three StatefulSets rolled; 8 new pods captured via namespace without pod ambient labels; all 15 Thanos pods running/captured; all 15 Thanos baseline target identities up (in-scope 20/20 baseline); tenancy/historical/cache/compact healthy; alerts quiet; capacity below thresholds. Treat an ingestor rollout timeout as an observation/poll condition, not automatic rollback, while pods are terminating or being replaced with progress.

- [x] **Step 5: Rollback.**

Revert this PR; StatefulSets roll with pod labels restored while namespace label remains. Distinguish slow from stuck: inspect StatefulSet `currentRevision`/`updateRevision`, pod revision labels, readiness, and termination progress; the 900-second termination grace on ingestors means a rollout can take time. If a replacement pod remains stuck after the reverted template is confirmed live and rollout progress has stopped, with PDB/ingestor availability and Thanos remote-write/tenant health checked, an explicitly human-authorized recovery may delete only the single stuck pod so the StatefulSet recreates it from the reverted template; do not delete multiple ingestor pods at once and never act without that authorization. Verify rollouts complete, targets/tenancy/cache/compact/LAN remain healthy.

**Completion gate:** PR merged; `thanos` Synced/Healthy; all three StatefulSets rolled/captured via namespace; all Thanos targets/tenancy/historical/cache/compact/LAN/alerts/capacity verified; rollback recorded.

---

### Task 7: Pre-stage WeKnora Postgres ServiceAccount, AuthorizationPolicy, and temporary NetworkPolicy rules

**Files:**
- Modify: `weknora/cluster.weknora.yaml` (add `ServiceAccount/weknora-postgres`; do not set `spec.serviceAccountName` yet)
- Modify: `weknora/istio-authorizationpolicies.yaml` (add `weknora-postgres-allow`; update comments)
- Modify: `weknora/networkpolicies.yaml` (add temporary outer-only `15008` rule and link-local kubelet-probe `8000` rule; keep existing rules; update comments)

**Interfaces:**
- Consumes: `weknora` Application Synced/Healthy; `weknora-1` unmeshed Running SA `weknora`, automount false, healthy `instances: 1`, `ContinuousArchiving`/`LastBackupSucceeded`; existing APs (`weknora-app-allow`, `weknora-docreader-allow`, `valkey-allow`, `weknora-frontend-allow-all`); NetworkPolicies `weknora-frontend` and `weknora-postgres`; four other WeKnora pods ambient with pod labels; live CNPG RoleBindings `weknora` and `weknora-barman-cloud` with subject `ServiceAccount/weknora/weknora`.
- Produces: `ServiceAccount/weknora/weknora-postgres` (`automountServiceAccountToken: false`); `AuthorizationPolicy/weknora-postgres-allow` principal-only with app/self/operator/prometheus rules; `NetworkPolicy/weknora-postgres` outer-only `15008` ingress rule for app/docreader, CNPG self, CNPG operator, and monitoring Prometheus pods plus a separate `169.254.7.127/32` -> TCP `8000` kubelet-probe ingress rule; Postgres still unmeshed on SA `weknora`; all existing flows unchanged.

- [x] **Step 1: Branch from latest `origin/main` and verify preconditions.**

```bash
git fetch origin
git worktree add .worktrees/istio-phase2-weknora-prep -b feat/istio-phase2-weknora-postgres-prep origin/main
cd .worktrees/istio-phase2-weknora-prep
kubectl config current-context
kubectl -n argocd get application weknora -o jsonpath='{.status.sync.status}{"\t"}{.status.health.status}{"\n"}'
kubectl -n weknora get pod weknora-1 -o json | jq -r '[.metadata.name,.metadata.uid,.spec.serviceAccountName,(.metadata.labels["istio.io/dataplane-mode"]//"-"),(.metadata.annotations["ambient.istio.io/redirection"]//"missing"),(.spec.automountServiceAccountToken|tostring)] | @tsv'
kubectl -n weknora get cluster weknora -o json | jq -r '[.status.phase,.status.readyInstances,.status.currentPrimary,([.status.conditions[]?|select(.status=="True")|.type]|join(","))] | @tsv'
kubectl -n weknora get networkpolicy weknora-postgres -o json | jq -r '[.spec.ingress[]?.ports[]?.port] | unique | sort'
kubectl -n weknora get rolebinding weknora weknora-barman-cloud -o json | jq -r '.items[] | [.metadata.name, ((.subjects//[])|map(.kind+":"+.namespace+":"+.name)|join(","))] | @tsv'
kubectl -n weknora get sa weknora-postgres -o name 2>/dev/null || echo "SA weknora-postgres absent (expected)"
```

Expected: `weknora` Synced/Healthy; `weknora-1` Running/unmeshed SA `weknora`, automount false; Cluster healthy/readyInstances 1 with `ContinuousArchiving` and `LastBackupSucceeded` true; existing NP unique ports `[5432,8000,9187]` with no `15008` and no `169.254.7.127/32`; both RoleBindings list `ServiceAccount:weknora:weknora`; SA `weknora-postgres` absent. Stop if not.

- [x] **Step 2: Add the dedicated ServiceAccount manifest (pre-stage only).**

At the top of `weknora/cluster.weknora.yaml`, before the `Cluster` document, add:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: weknora-postgres
  namespace: weknora
automountServiceAccountToken: false
---
```

Add a comment above it stating it is pre-staged for the immutable `Cluster.spec.serviceAccountName` migration and will be projected by CNPG's `kube-api-access` token; do not add `serviceAccountName` to the Cluster yet. Do not modify the existing `weknora` SA owned by the chart or any Secret.

- [x] **Step 3: Add the principal-only Postgres AuthorizationPolicy.**

Append this document to `weknora/istio-authorizationpolicies.yaml`:

```yaml
---
# L4 ztunnel ALLOW policy for the WeKnora CNPG Postgres instance. The app and
# docreader share SA weknora; the Postgres has its own SA weknora-postgres. This
# policy activates when the weknora namespace label captures the Postgres in
# Task 9; while the Postgres remains unmeshed it is inert. No ipBlock or
# NetworkPolicy allowance remains after retirement. Port 5432 is principal-only.
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: weknora-postgres-allow
  namespace: weknora
spec:
  selector:
    matchLabels:
      cnpg.io/cluster: weknora
  action: ALLOW
  rules:
  - from:
    - source:
        principals:
        - cluster.local/ns/weknora/sa/weknora
    to:
    - operation:
        ports: ["5432"]
  - from:
    - source:
        principals:
        - cluster.local/ns/weknora/sa/weknora-postgres
    to:
    - operation:
        ports: ["5432", "8000"]
  - from:
    - source:
        principals:
        - cluster.local/ns/cnpg-system/sa/cnpg-manager
    to:
    - operation:
        ports: ["8000"]
  - from:
    - source:
        principals:
        - cluster.local/ns/monitoring/sa/prom-kp-prometheus
    to:
    - operation:
        ports: ["9187"]
```

Update the file header: remove/supersede any "CNPG stays unmeshed" statement; state that in Phase 2 all five WeKnora workloads will be captured after Task 9, the Postgres has dedicated SA `weknora-postgres`, app/docreader share SA `weknora`, and no `ipBlock`/paired `15008` rules remain after retirement (this policy is inert until Task 9). Preserve the four existing AP documents unchanged in selector/rules.

- [x] **Step 4: Add the temporary outer-only `15008` and link-local probe NetworkPolicy rules.**

Under `NetworkPolicy/weknora-postgres` in `weknora/networkpolicies.yaml`, add these two ingress rules before the existing ingress rules (keep the existing `5432`, `8000`, and `9187` rules unchanged for rollback until retirement):

```yaml
    - from:
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: weknora
              app.kubernetes.io/instance: weknora
              app.kubernetes.io/component: app
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: weknora
              app.kubernetes.io/instance: weknora
              app.kubernetes.io/component: docreader
        - podSelector:
            matchLabels:
              cnpg.io/cluster: weknora
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: cnpg-system
          podSelector:
            matchLabels:
              app.kubernetes.io/name: cloudnative-pg
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: monitoring
          podSelector:
            matchLabels:
              app.kubernetes.io/name: prometheus
      ports:
        - protocol: TCP
          port: 15008
    # Kubelet health probes are SNATed to 169.254.7.127 after ambient capture;
    # while this transitional NetworkPolicy still selects the Postgres pods,
    # this separate rule is required for probes on the CNPG status port 8000
    # (runbook pattern rule 4b). Delete this rule with the whole NetworkPolicy
    # after capture and flow verification.
    - from:
        - ipBlock:
            cidr: 169.254.7.127/32
      ports:
        - protocol: TCP
          port: 8000
```

The `15008` rule is outer-only (no inner port in the same rule); the probe rule is a separate `ipBlock` rule for port `8000` only. Update the file comment to note `weknora-postgres` is still present transitionally and will be deleted after capture/verification, while `weknora-frontend` stays as the boundary policy. Do not delete either NetworkPolicy yet.

- [x] **Step 5: Assert, validate, commit, and open the PR.**

```bash
set -euo pipefail
test "$(yq ea 'select(.kind=="ServiceAccount" and .metadata.name=="weknora-postgres") | .automountServiceAccountToken' weknora/cluster.weknora.yaml)" = false
test -z "$(yq ea 'select(.kind=="Cluster" and .metadata.name=="weknora") | .spec.serviceAccountName // ""' weknora/cluster.weknora.yaml)"
# AP assertions via jq (avoid yq multi-doc/compound-operator quirks): exact complete shape.
# Every rule must have exactly one source/operation and the four principal/port pairs must match exactly.
AP_JSON=$(yq -o=json '.' weknora/istio-authorizationpolicies.yaml | jq -s '[.[] | select(.kind=="AuthorizationPolicy" and .metadata.name=="weknora-postgres-allow")][0]')
AP_CHECK=$(echo "$AP_JSON" | jq -r '
  (.spec | keys|sort == ["action","rules","selector"]) and
  .spec.action == "ALLOW" and
  (.spec.selector | keys|sort == ["matchLabels"]) and
  .spec.selector.matchLabels == {"cnpg.io/cluster":"weknora"} and
  ((.spec.rules|length) == 4) and
  ([.spec.rules[] | select((.from|length)!=1 or (.to|length)!=1)] | length == 0) and
  ([.spec.rules[] | .from[0] | select((keys|sort) != ["source"])] | length == 0) and
  ([.spec.rules[] | .from[0].source | select((keys|sort) != ["principals"])] | length == 0) and
  ([.spec.rules[] | select((.from[0].source.principals|length) != 1)] | length == 0) and
  ([.spec.rules[] | .to[0] | select((keys|sort) != ["operation"])] | length == 0) and
  ([.spec.rules[] | .to[0].operation | select((keys|sort) != ["ports"])] | length == 0) and
  ([.spec.rules[] | [.from[0].source.principals[0], ([.to[0].operation.ports[]] | sort)]] | sort == [
    ["cluster.local/ns/cnpg-system/sa/cnpg-manager",["8000"]],
    ["cluster.local/ns/monitoring/sa/prom-kp-prometheus",["9187"]],
    ["cluster.local/ns/weknora/sa/weknora",["5432"]],
    ["cluster.local/ns/weknora/sa/weknora-postgres",["5432","8000"]]
  ])
')
test "$AP_CHECK" = true
# NP assertions: exact complete shape including every peer selector, not just port tuples.
NP_JSON=$(yq -o=json '.' weknora/networkpolicies.yaml | jq -s '[.[] | select(.kind=="NetworkPolicy" and .metadata.name=="weknora-postgres")][0]')
NP_CHECK=$(echo "$NP_JSON" | jq -r '
  (.spec | keys|sort == ["ingress","podSelector","policyTypes"]) and
  .spec.podSelector.matchLabels == {"cnpg.io/cluster":"weknora"} and
  (.spec.policyTypes == ["Ingress"]) and
  (.spec.ingress | length == 5) and
  ([.spec.ingress[] | select((keys|sort) != ["from","ports"])] | length == 0) and
  ([.spec.ingress[] | [.ports[]?.port] | sort] | sort == [[5432],[5432,8000],[8000],[9187],[15008]]) and
  ([.spec.ingress[] | select(([.ports[]?.port] | index(15008)) != null) | .from | length] == [5]) and
  ([.spec.ingress[] | select(([.ports[]?.port] | index(15008)) != null) | .from[] |
     if (.podSelector.matchLabels == {"app.kubernetes.io/name":"weknora","app.kubernetes.io/instance":"weknora","app.kubernetes.io/component":"app"} and (keys|sort)==["podSelector"]) then "app"
     elif (.podSelector.matchLabels == {"app.kubernetes.io/name":"weknora","app.kubernetes.io/instance":"weknora","app.kubernetes.io/component":"docreader"} and (keys|sort)==["podSelector"]) then "docreader"
     elif (.podSelector.matchLabels == {"cnpg.io/cluster":"weknora"} and (keys|sort)==["podSelector"]) then "cnpg-self"
     elif (.namespaceSelector.matchLabels == {"kubernetes.io/metadata.name":"cnpg-system"} and .podSelector.matchLabels == {"app.kubernetes.io/name":"cloudnative-pg"} and (keys|sort)==["namespaceSelector","podSelector"]) then "cnpg-operator"
     elif (.namespaceSelector.matchLabels == {"kubernetes.io/metadata.name":"monitoring"} and .podSelector.matchLabels == {"app.kubernetes.io/name":"prometheus"} and (keys|sort)==["namespaceSelector","podSelector"]) then "monitoring-prometheus"
     else "unexpected" end] | sort == ["app","cnpg-operator","cnpg-self","docreader","monitoring-prometheus"]) and
  ([.spec.ingress[] | select(([.ports[]?.port] | sort) == [8000]) | select((.from|length) != 1 or (.from[0]|keys|sort) != ["ipBlock"] or .from[0].ipBlock != {"cidr":"169.254.7.127/32"})] | length == 0) and
  ([.spec.ingress[] | select(([.ports[]?.port] | sort) == [5432]) | select((.from|length) != 1 or (.from[0]|keys|sort) != ["podSelector"] or .from[0].podSelector.matchLabels != {"app.kubernetes.io/name":"weknora","app.kubernetes.io/instance":"weknora","app.kubernetes.io/component":"app"})] | length == 0) and
  ([.spec.ingress[] | select(([.ports[]?.port] | sort) == [5432,8000]) | select((.from|length) != 1 or (.from[0]|keys|sort) != ["namespaceSelector"] or .from[0].namespaceSelector.matchLabels != {"kubernetes.io/metadata.name":"cnpg-system"})] | length == 0) and
  ([.spec.ingress[] | select(([.ports[]?.port] | sort) == [9187]) | select((.from|length) != 1 or (.from[0]|keys|sort) != ["namespaceSelector","podSelector"] or .from[0].namespaceSelector.matchLabels != {"kubernetes.io/metadata.name":"monitoring"} or .from[0].podSelector.matchLabels != {"app.kubernetes.io/name":"prometheus"})] | length == 0)
')
test "$NP_CHECK" = true
git add weknora/cluster.weknora.yaml weknora/istio-authorizationpolicies.yaml weknora/networkpolicies.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "feat(istio): pre-stage WeKnora Postgres identity and policies"
git push -u origin feat/istio-phase2-weknora-postgres-prep
gh pr create --base main --head feat/istio-phase2-weknora-postgres-prep \
  --title "feat(istio): pre-stage WeKnora Postgres identity and policies" \
  --body "Pre-stages ServiceAccount weknora-postgres, principal-only AuthorizationPolicy weknora-postgres-allow, temporary outer-only 15008 ingress rule, and separate link-local 169.254.7.127/32 -> 8000 kubelet-probe rule on NetworkPolicy/weknora-postgres for the Phase 2 WeKnora capture. All changes are inert while the CNPG cluster remains unmeshed; no namespace label or serviceAccountName change yet. Spec/Plan: docs/superpowers/{specs,plans}/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces*"
```

Expected: SA assertion false; Cluster serviceAccountName absent; `AP_CHECK=true` (exact action/selector/rule count/one source+operation per rule/one principal per rule/no ipBlock or extra keys/exact four principal+port pairs); `NP_CHECK=true` (exact podSelector/policyTypes/5 rules/all peers for 15008 and inner rules/separate link-local probe rule/no 15008+inner pairing); repo hook `weknora-extension-versions` passes (unaffected); validators pass; PR opened. Wait for merge and `weknora` Application Synced/Healthy.

- [x] **Step 6: Post-merge verification (pre-stage only, no capture).**

```bash
kubectl -n argocd get application weknora -o jsonpath='{.status.sync.status}{"\t"}{.status.health.status}{"\n"}'
kubectl -n weknora get sa weknora-postgres -o json | jq -r '[.metadata.name,.automountServiceAccountToken] | @tsv'
kubectl -n weknora get authorizationpolicy weknora-postgres-allow -o json | jq -r '[.spec.selector.matchLabels["cnpg.io/cluster"],([.spec.rules[]|([.from[0].source.principals[0],(.to[0].operation.ports|join(","))]|join("->"))]|join(";")),([.status.conditions[]?|select(.type=="ZtunnelAccepted")|.status]|join(","))] | @tsv'
kubectl -n weknora get networkpolicy weknora-postgres -o json | jq -r '.spec.ingress[] | [([.from[]? | ((.podSelector.matchLabels//{})|tostring) + ((.namespaceSelector.matchLabels//{})|tostring) + ((.ipBlock.cidr//"")|tostring)] | join(";")), ([.ports[].port]|join(","))] | @tsv'
kubectl -n weknora get pod weknora-1 -o json | jq -r '[.metadata.name,.metadata.uid,.spec.serviceAccountName,(.metadata.annotations["ambient.istio.io/redirection"]//"missing")] | @tsv'
```

Run Common recipes: in-scope targets (20/20; `weknora/postgres` target still up), capture alerts quiet, CNPG health/backup, ztunnel dump (Postgres still `TCP`, existing WeKnora four pods HBONE), app/frontend/DB flows unchanged, no new denies; verify SA not automounted and no `serviceAccountName` change. Expected: `weknora` Synced/Healthy; SA exists with automount false; AP exists and `ZtunnelAccepted=True`; NP contains the 15008 and 169.254.7.127/32 probe rules plus existing rules; Postgres pod unchanged/unmeshed SA `weknora`; targets/flows/backup/alerts unchanged.

- [x] **Step 7: Rollback.**

Full revert is allowed only before Task 8 merges. Before Task 8, revert the PR: SA/AP/NP changes are inert while Postgres is unmeshed; verify the SA is absent, AP/NP restored, and existing Postgres/app/metrics/backup flows unchanged. After Task 8 merges, never revert `ServiceAccount/weknora-postgres` or its RoleBindings; after Task 9 captures Postgres, never remove `AuthorizationPolicy/weknora-postgres-allow` while Postgres remains captured. Rollback of the temporary NetworkPolicy rules is conditional on capture state: before Task 9 capture, removing only the temporary `15008`/link-local rules is safe because Postgres is unmeshed and the inner rules cover plaintext flows; while Postgres is captured and selected by `NetworkPolicy/weknora-postgres`, retain both temporary rules (or restore the complete NetworkPolicy first); remove temporary rules only after Postgres is unmeshed and plaintext connectivity/probes have recovered. Keep the SA, AP, and Cluster `serviceAccountName` intact in all post-Task-8 rollbacks. Do not proceed to Task 8 until this pre-stage is merged/verified.

**Completion gate:** PR merged; `weknora` Synced/Healthy; SA/AP/NP present and inert; AP accepted; Postgres still unmeshed and healthy; targets/alerts/flows unchanged; rollback recorded.

---

### Task 8: Migrate WeKnora CNPG to dedicated ServiceAccount `weknora-postgres`

**Files:**
- Modify: `weknora/cluster.weknora.yaml` (`spec.serviceAccountName: weknora-postgres`; update immutable-field comment)

**Interfaces:**
- Consumes: Task 7 SA/AP/NP pre-staged and live; live RoleBindings `weknora` and `weknora-barman-cloud` with `ServiceAccount/weknora/weknora` and no new SA subject; `weknora-1` unmeshed/healthy; no namespace label; backups complete.
- Produces: live pre-patched RoleBindings with both old and new SA subjects before merge; CNPG `spec.serviceAccountName: weknora-postgres`; Postgres pod recreated unmeshed with SA `weknora-postgres`, automount false, projected token; after verification old `weknora` subject removed from both RoleBindings; app SA loses CNPG read access; CNPG healthy/backup-archiving.

- [x] **Step 1: Branch from latest `origin/main` and record preconditions.**

```bash
git fetch origin
git worktree add .worktrees/istio-phase2-weknora-sa -b feat/istio-phase2-weknora-sa origin/main
cd .worktrees/istio-phase2-weknora-sa
kubectl config current-context
kubectl -n argocd get application weknora -o jsonpath='{.status.sync.status}{"\t"}{.status.health.status}{"\n"}'
kubectl -n weknora get sa weknora-postgres -o json | jq -r '[.metadata.name,.automountServiceAccountToken] | @tsv'
kubectl -n weknora get cluster weknora -o json | jq -r '[.spec.serviceAccountName // "(unset)",.status.phase,.status.readyInstances,.status.currentPrimary] | @tsv'
kubectl -n weknora get pod weknora-1 -o json | jq -r '[.metadata.name,.metadata.uid,.spec.serviceAccountName,(.spec.automountServiceAccountToken|tostring)] | @tsv' | tee /tmp/phase2-weknora-pod-before.tsv
kubectl -n weknora get rolebinding weknora weknora-barman-cloud -o json | jq -r '.items[] | [.metadata.name, ((.subjects//[])|map(.kind+":"+.namespace+":"+.name)|join(","))] | @tsv'
kubectl -n weknora get backups.postgresql.cnpg.io -o json | jq -r '.items[] | [.metadata.name,.status.phase] | @tsv' | tail -5
```

Expected: `weknora` Synced/Healthy; SA `weknora-postgres` exists with automount false; Cluster `serviceAccountName` unset (`(unset)`), healthy/readyInstances 1; `weknora-1` unmeshed SA `weknora` automount false; both RoleBindings only subject `ServiceAccount:weknora:weknora`; latest backup completed. Stop if not. Optional server dry-run of the spec change (no mutation):

```bash
kubectl -n weknora patch cluster weknora --dry-run=server --type=merge -p '{"spec":{"serviceAccountName":"weknora-postgres"}}' >/tmp/weknora-sa-dryrun.out && echo dry-run-ok
```

- [x] **Step 2: Pre-patch both live CNPG-generated RoleBindings with the new SA subject (orchestrator; do not commit).**

Run before merging the PR so the recreated pod has permissions from first start:

```bash
set -euo pipefail
for rb in weknora weknora-barman-cloud; do
  kubectl -n weknora get rolebinding "$rb" -o json \
    | jq --arg ns weknora --arg sa weknora-postgres '
        .subjects = (((.subjects // []) + [{kind:"ServiceAccount",name:$sa,namespace:$ns}])
        | unique_by([.kind, (.namespace // ""), (.name // "")]))' \
    | kubectl replace -f -
done
kubectl -n weknora get rolebinding weknora weknora-barman-cloud -o json \
  | jq -r '.items[] | [.metadata.name, ((.subjects//[])|map(.kind+":"+.namespace+":"+.name)|join(","))] | @tsv'
```

Expected: both RoleBindings list both `ServiceAccount:weknora:weknora` and `ServiceAccount:weknora:weknora-postgres` (order may differ); no other subjects lost. Verify the new SA's effective permissions before merging (repeat immediately before merge):

```bash
for cmd in \
  'get secret/postgres-weknora-user' \
  'get secret/s3-cnpg-weknora' \
  'get clusters.postgresql.cnpg.io/weknora' \
  'update clusters.postgresql.cnpg.io/weknora --subresource=status' \
  'get objectstores.barmancloud.cnpg.io/weknora-s3'; do
  printf 'pre-merge new-SA %s: ' "$cmd"
  kubectl auth can-i $cmd --as=system:serviceaccount:weknora:weknora-postgres -n weknora | grep -qx yes || { echo 'DENIED'; false; }
done
```

Every pre-merge check must return `yes`; do not merge if any is `no`. Do not print Secret data or resourceVersion. If pre-patch must be aborted before merge, remove only the new subject from both RoleBindings with the same replace pattern and verify the old subject remains.

- [x] **Step 3: Add the immutable `serviceAccountName` to the Cluster manifest.**

In `weknora/cluster.weknora.yaml` under the `Cluster` `spec:` add:

```yaml
  # Dedicated workload identity for ambient AuthorizationPolicy. This field is
  # immutable once set (do not remove in rollback without recreating the
  # cluster). CNPG 1.31's createRoleBinding is create-only, so existing
  # RoleBindings were pre-patched before this change.
  serviceAccountName: weknora-postgres
```

Do not modify the pre-staged SA, AP, NP, workload images, storage, or backup plugin.

- [x] **Step 4: Assert, validate, commit, and open the PR.**

```bash
set -euo pipefail
test "$(yq ea 'select(.kind=="Cluster" and .metadata.name=="weknora") | .spec.serviceAccountName' weknora/cluster.weknora.yaml)" = weknora-postgres
test "$(yq ea 'select(.kind=="ServiceAccount" and .metadata.name=="weknora-postgres") | .automountServiceAccountToken' weknora/cluster.weknora.yaml)" = false
git add weknora/cluster.weknora.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "feat(istio): migrate WeKnora CNPG to dedicated ServiceAccount"
git push -u origin feat/istio-phase2-weknora-sa
gh pr create --base main --head feat/istio-phase2-weknora-sa \
  --title "feat(istio): migrate WeKnora CNPG to dedicated ServiceAccount" \
  --body "Sets immutable Cluster.weknora spec.serviceAccountName to pre-staged weknora-postgres after pre-patching CNPG RoleBindings. Cluster remains unmeshed; namespace label/capture follows in a separate PR. Spec/Plan: docs/superpowers/{specs,plans}/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces*"
```

Expected: assertions/validators pass; repo hook `weknora-extension-versions` passes (unaffected); the Step 2 pre-merge new-SA `can-i` matrix was repeated immediately before merge and returned `yes` for every row; PR opened. Schedule this task during low activity: the CNPG operator recreates `weknora-1` with the new SA (single-instance brief restart). Wait for merge and ArgoCD `weknora` sync; do not remove the old subject until Step 5 passes.

- [x] **Step 5: Post-merge rollout verification and RoleBinding cleanup.**

```bash
set -euo pipefail
kubectl -n argocd get application weknora -o jsonpath='{.status.sync.status}{"\t"}{.status.health.status}{"\n"}'
OLD_UID=$(cut -f2 /tmp/phase2-weknora-pod-before.tsv)
# Fail closed unless the CNPG pod is recreated on the new SA with a new UID.
RC_SA_READY=0
for i in $(seq 1 60); do
  pod_json=$(kubectl -n weknora get pod weknora-1 -o json 2>/dev/null) || { sleep 10; continue; }
  sa=$(jq -r '.spec.serviceAccountName' <<<"$pod_json")
  uid=$(jq -r '.metadata.uid' <<<"$pod_json")
  if [ "$sa" = weknora-postgres ] && [ "$uid" != "$OLD_UID" ]; then RC_SA_READY=1; break; fi
  sleep 10
done
if [ "$RC_SA_READY" -ne 1 ]; then
  echo 'STOP: weknora-1 did not roll to SA weknora-postgres with a new UID'
  kubectl -n weknora get pod weknora-1 -o json | jq -r '[.metadata.name,.metadata.uid,.spec.serviceAccountName,.status.phase] | @tsv'
  false
fi
kubectl -n weknora wait --for=condition=Ready pod/weknora-1 --timeout=10m
kubectl -n weknora get cluster weknora -o json | jq -r '[.spec.serviceAccountName,.status.phase,.status.readyInstances,.status.currentPrimary,([.status.conditions[]?|select(.type=="ContinuousArchiving" or .type=="LastBackupSucceeded")|.type+"="+.status]|join(","))] | @tsv'
kubectl -n weknora get pod weknora-1 -o json | jq -e '
  .spec.serviceAccountName == "weknora-postgres" and
  .spec.automountServiceAccountToken == false and
  ([.spec.volumes[]? | select(.name=="kube-api-access") | .projected.sources[]? | select(.serviceAccountToken != null)] | length == 1)
' >/dev/null
kubectl -n weknora get pod weknora-1 -o json | jq -r '[.metadata.name,.metadata.uid,.metadata.creationTimestamp,.spec.serviceAccountName,(.spec.automountServiceAccountToken|tostring),(.metadata.labels["istio.io/dataplane-mode"]//"-"),(.metadata.annotations["ambient.istio.io/redirection"]//"missing"),([.spec.volumes[]?|select(.name=="kube-api-access")|.projected.sources[]?|select(.serviceAccountToken != null)|"projected-serviceAccountToken"]|join(","))] | @tsv'
kubectl -n weknora get rolebinding weknora weknora-barman-cloud -o json | jq -r '.items[] | [.metadata.name, ((.subjects//[])|map(.kind+":"+.namespace+":"+.name)|join(","))] | @tsv'
```

Run Common recipes: targets (`weknora/postgres` up, in-scope 20/20), alerts (`IstioPodNotCaptured`, `IstioPolicyDenials`, `CNPG.*`, `WeKnora*`, `PrometheusExt.*`, `OtelCollector.*` quiet), CNPG backup list/WAL condition plus a successful WAL archive timestamp after the pod recreation, app health, LAN frontend, ztunnel dump (Postgres still TCP/unmeshed), capacity. Confirm pod is new UID, Running/unmeshed, SA `weknora-postgres`, automount false, `kube-api-access` projected-serviceAccountToken source present, and CNPG healthy; no namespace label yet. If the pod did not roll, UID is unchanged, SA is wrong, token projection is missing, or CNPG/backups are unhealthy, stop before touching RoleBindings and use the forward-recovery procedure in Step 6. Then remove the old `weknora` subject from both RoleBindings on the live cluster (orchestrator; not committed):

```bash
for rb in weknora weknora-barman-cloud; do
  kubectl -n weknora get rolebinding "$rb" -o json \
    | jq '.subjects = ((.subjects // []) | map(select(.kind!="ServiceAccount" or .name!="weknora" or .namespace!="weknora")))' \
    | kubectl replace -f -
done
kubectl -n weknora get rolebinding weknora weknora-barman-cloud -o json \
  | jq -r '.items[] | [.metadata.name, ((.subjects//[])|map(.kind+":"+.namespace+":"+.name)|join(","))] | @tsv'
for cmd in \
  'get secret/postgres-weknora-user' \
  'get secret/s3-cnpg-weknora' \
  'get clusters.postgresql.cnpg.io/weknora' \
  'update clusters.postgresql.cnpg.io/weknora --subresource=status' \
  'get objectstores.barmancloud.cnpg.io/weknora-s3'; do
  printf 'new %s: ' "$cmd"
  kubectl auth can-i $cmd --as=system:serviceaccount:weknora:weknora-postgres -n weknora || true
done
for cmd in \
  'get secret/postgres-weknora-user' \
  'get secret/s3-cnpg-weknora' \
  'get clusters.postgresql.cnpg.io/weknora' \
  'update clusters.postgresql.cnpg.io/weknora --subresource=status' \
  'get objectstores.barmancloud.cnpg.io/weknora-s3'; do
  printf 'old %s: ' "$cmd"
  kubectl auth can-i $cmd --as=system:serviceaccount:weknora:weknora -n weknora || true
done
```

Expected: both RoleBindings list only `ServiceAccount:weknora:weknora-postgres` (plus any unrelated subjects if present); new SA answers `yes` for `secret/postgres-weknora-user`, `secret/s3-cnpg-weknora`, `clusters.postgresql.cnpg.io/weknora`, status subresource update on that cluster, and `objectstores.barmancloud.cnpg.io/weknora-s3`; old app SA answers `no` for all five named CNPG permissions; pod new UID unmeshed on new SA with projected token; Cluster healthy, record the pod recreation timestamp and require `cnpg_pg_stat_archiver_last_archived_time > transition` and `barman_cloud_cloudnative_pg_io_last_available_backup_timestamp > 0` (Common recipes) before removing the old subject; backups/metrics/app unaffected; no new denials.

- [x] **Step 6: Rollback.**

`spec.serviceAccountName` is immutable once set; do not revert it in place, do not delete `ServiceAccount/weknora-postgres`, and do not restore the old `weknora` subject to CNPG RoleBindings as a rollback. Keep the migrated SA/RoleBindings and the unmeshed cluster. If Task 8's PR must be rolled back before it merges/live sync, remove the new subject from both RoleBindings only while the old subject remains; that is pre-merge rollback, not post-merge rollback. Any later capture/policy rollback proceeds without reverting the SA migration.

**Forward recovery after a failed post-merge migration:** never remove the immutable field or the SA. Repair in place without restoring the old SA as a rollback: confirm both RoleBindings still contain the new-SA subject (re-apply the Step 2 deduplicated pre-patch if missing), re-run the full new-SA `can-i` matrix, inspect CNPG operator events/logs and the pod for admission/RBAC/token errors, verify `serviceAccountName` and the projected `serviceAccountToken` source on the recreated pod, and let CNPG reconcile/recreate it. Keep the old subject if it was not yet removed until the new pod is Ready/healthy; if it was already removed, fix the new-SA RBAC/token/pod issue instead of restoring the old subject. If the pod cannot become healthy, stop and escalate; recreating the Cluster to remove the field is a separate destructive operation and out of scope.

**Completion gate:** PR merged; pre-patch and pre-merge new-SA `can-i` checks passed; pod recreated with new UID unmeshed on `weknora-postgres` with projected token source; old subject removed; full new-SA allow/old-SA deny `can-i` matrix passed; Cluster healthy with post-recreation WAL archive/backups/metrics/app/LAN/alerts pass; namespace label still absent; rollback/forward-recovery recorded.

---

### Task 9: Label the `weknora` namespace and capture the WeKnora Postgres

**Files:**
- Modify: `weknora/namespace.weknora.yaml`

**Interfaces:**
- Consumes: Tasks 7–8 verified; SA `weknora-postgres` automount false; AP `weknora-postgres-allow` accepted; NP `weknora-postgres` has pre-staged outer `15008` rule, separate link-local `169.254.7.127/32` -> `8000` probe rule, and existing inner rules; Postgres unmeshed SA `weknora-postgres`; four other WeKnora pods ambient via pod labels; RoleBindings migrated to new SA; backup healthy.
- Produces: `Namespace/weknora` labeled `istio.io/dataplane-mode: ambient`; Postgres dynamically captured via namespace label (`redirection=enabled`, HBONE) with SA `weknora-postgres`; all five WeKnora pods captured; postgres AP active; NP still present; no pod template rollouts; four pods retain pod labels.

- [x] **Step 1: Branch from latest `origin/main` and verify preconditions.**

```bash
git fetch origin
git worktree add .worktrees/istio-phase2-weknora-namespace -b feat/istio-phase2-weknora-namespace origin/main
cd .worktrees/istio-phase2-weknora-namespace
kubectl config current-context
kubectl -n argocd get application weknora -o jsonpath='{.status.sync.status}{"\t"}{.status.health.status}{"\n"}'
kubectl get ns weknora -o json | jq -r '.metadata.labels["istio.io/dataplane-mode"] // "none"'
kubectl -n weknora get pods -o json | jq -r '.items[] | [
  .metadata.name,.metadata.uid,.status.phase,
  ([.status.conditions[]?|select(.type=="Ready")|.status]|join(",")),
  ([.status.containerStatuses[]?|.name+"="+(.restartCount|tostring)]|sort|join(",")),
  ([.status.initContainerStatuses[]?|.name+"="+(.restartCount|tostring)]|sort|join(",")),
  .spec.serviceAccountName,
  (.metadata.labels["istio.io/dataplane-mode"]//"-"),
  (.metadata.annotations["ambient.istio.io/redirection"]//"missing")
] | @tsv' | sort | tee /tmp/phase2-weknora-before-capture.tsv
AP_JSON=$(kubectl -n weknora get authorizationpolicy weknora-postgres-allow -o json)
NP_JSON=$(kubectl -n weknora get networkpolicy weknora-postgres -o json)
echo "$AP_JSON" | jq -r '([.status.conditions[]?|select(.type=="ZtunnelAccepted")|.status]|join(","))'
echo "$NP_JSON" | jq -r '[.spec.ingress[].ports[].port] | unique | sort'
echo "$NP_JSON" | jq -r '[.spec.ingress[] | select(([.ports[]?.port] | sort) == [8000]) | .from[] | select(.ipBlock.cidr == "169.254.7.127/32")] | length'
# Apply the complete AP_CHECK and NP_CHECK jq expressions from Task 7 Step 5 to these live $AP_JSON/$NP_JSON objects; both must print true before labeling.
kubectl -n weknora get cluster weknora -o json | jq -r '[.spec.serviceAccountName,.status.phase,.status.readyInstances] | @tsv'
kubectl -n weknora get rolebinding weknora weknora-barman-cloud -o json | jq -r '.items[] | [.metadata.name, ((.subjects//[])|map(.name)|join(","))] | @tsv'
```

Expected: `weknora` Synced/Healthy; namespace no ambient label; all five pod baseline rows saved (Postgres unmeshed SA `weknora-postgres`; regular and native init-container restart counts recorded); AP accepted and complete exact shape passes; NP unique ports have `5432,8000,9187,15008` and exactly one `169.254.7.127/32` -> `8000` probe rule and complete exact shape passes; Cluster serviceAccountName `weknora-postgres`, healthy/ready 1; both RoleBindings subjects only new SA (or no old `weknora` subject). Stop if not.

- [x] **Step 2: Add the namespace label.**

In `weknora/namespace.weknora.yaml`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  labels:
    istio.io/dataplane-mode: ambient
    kubernetes.io/metadata.name: weknora
  name: weknora
```

This is the capture change; do not change other manifests in this PR.

- [x] **Step 3: Assert, validate, commit, and open the PR.**

```bash
set -euo pipefail
test "$(yq -r '.metadata.labels["istio.io/dataplane-mode"]' weknora/namespace.weknora.yaml)" = ambient
test "$(yq -r '.metadata.labels["kubernetes.io/metadata.name"]' weknora/namespace.weknora.yaml)" = weknora
git add weknora/namespace.weknora.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "feat(istio): label weknora namespace and capture Postgres"
git push -u origin feat/istio-phase2-weknora-namespace
gh pr create --base main --head feat/istio-phase2-weknora-namespace \
  --title "feat(istio): label weknora namespace and capture Postgres" \
  --body "Adds ambient namespace label to weknora; dynamically captures the pre-staged dedicated-SA CNPG Postgres while all existing WeKnora pods retain pod labels. NetworkPolicy/weknora-postgres remains until retirement PR. Spec/Plan: docs/superpowers/{specs,plans}/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces*"
```

Expected: assertions/validators pass; PR opened. Wait for merge and `weknora` Application Synced/Healthy; allow the istio-cni node agent to reconcile the namespace pods (namespace informer enqueues existing pods; no restart expected). Stop and investigate/rollback if Postgres never gets `redirection=enabled`.

- [x] **Step 4: Post-merge live verification (capture gate; do not delete NetworkPolicy yet).**

```bash
kubectl get ns weknora -o json | jq -r '.metadata.labels["istio.io/dataplane-mode"]'
kubectl -n weknora get pods -o json | jq -r '.items[] | [
  .metadata.name,.metadata.uid,.status.phase,
  ([.status.conditions[]?|select(.type=="Ready")|.status]|join(",")),
  ([.status.containerStatuses[]?|.name+"="+(.restartCount|tostring)]|sort|join(",")),
  ([.status.initContainerStatuses[]?|.name+"="+(.restartCount|tostring)]|sort|join(",")),
  .spec.serviceAccountName,
  (.metadata.labels["istio.io/dataplane-mode"]//"-"),
  (.metadata.annotations["ambient.istio.io/redirection"]//"missing"),
  (.metadata.annotations["cni.projectcalico.org/allowedSourcePrefixes"]//"none")
] | @tsv' | sort | tee /tmp/phase2-weknora-after-capture.tsv
# Pods must keep the same names/UIDs/readiness and regular+native-init restart counts;
# only the redirection column (column 9) changes to enabled for Postgres.
diff -u <(cut -f1-8 /tmp/phase2-weknora-before-capture.tsv) <(cut -f1-8 /tmp/phase2-weknora-after-capture.tsv)
test "$(cut -f9 /tmp/phase2-weknora-after-capture.tsv | sort -u)" = enabled
AP_JSON=$(kubectl -n weknora get authorizationpolicy weknora-postgres-allow -o json)
NP_JSON=$(kubectl -n weknora get networkpolicy weknora-postgres -o json)
echo "$AP_JSON" | jq -r '([.status.conditions[]?|select(.type=="ZtunnelAccepted")|.status]|join(","))'
echo "$NP_JSON" | jq -r '[.spec.ingress[].ports[].port] | unique | sort'
kubectl -n weknora get pod weknora-1 -o json | jq -r '[.metadata.name,.status.phase,([.status.conditions[]?|select(.type=="Ready")|.status]|join(",")),([.status.containerStatuses[]?.restartCount]|join(",")),([.status.initContainerStatuses[]?.restartCount]|join(","))] | @tsv'
kubectl -n weknora get deploy weknora-app weknora-docreader -o json | jq -r '.items[] | [.metadata.name,.status.readyReplicas,.status.unavailableReplicas] | @tsv'
kubectl -n weknora logs deploy/weknora-app --since=10m --tail=200 | rg -i 'connection refused|connection reset|too many connections|database.*error|postgres.*error' || true
kubectl -n weknora logs deploy/weknora-docreader --since=10m --tail=200 | rg -i 'connection refused|connection reset|too many connections|database.*error|postgres.*error' || true
```

Run Common recipes: expected Running set/KSM annotation UID diff; both-replica KSM namespace/alert; in-scope targets (`weknora/postgres` up; 20/20 baseline); ztunnel dump (all five WeKnora workloads HBONE; Postgres SA `weknora-postgres`); CNPG healthy/backups; app/docreader/valkey/frontend flows; LAN `https://weknora.k8s.somemissing.info/`; network policy still allows app/operator/Prometheus; capture alert 0 after 5m window; `IstioPolicyDenials` 0; capacity. Confirm existing pod UIDs unchanged (namespace label capture should not restart pods), Postgres pod UID unchanged and now captured with `redirection=enabled`, `Ready=True`, and restart counts unchanged (kubelet probes pass via the temporary link-local `8000` rule); existing four still pod-labeled ambient; no old `weknora` RoleBinding subject. Check app/docreader readiness/restart counts and recent connection-error logs; exercise a new app request/health check and confirm new database connections work rather than relying only on pre-capture pooled connections (app→Postgres connections may reset on capture; record any reset and verify recovery; do not print secrets). Check VolSync movers in `weknora` after label (if run observed, confirm captured/completed; otherwise record pending for final audit).

Expected: namespace ambient; all five pods captured; all five pod names/UIDs/readiness and regular+native-init restart counts match `/tmp/phase2-weknora-before-capture.tsv`; Postgres uses SA `weknora-postgres` and HBONE with `Ready=True`; AP accepted; backup/app/metrics/LAN/flows healthy including a new app DB request and WAL archive after capture timestamp; no denies; no capacity breach; `NetworkPolicy/weknora-postgres` still present with temporary `15008` and probe rules.

- [x] **Step 5: Rollback.**

Revert the namespace label PR. Because the four other WeKnora pods still carry pod-level ambient labels, they remain captured; Postgres has no pod label and returns unmeshed, remaining protected by `NetworkPolicy/weknora-postgres` (inner rules) and pre-staged SA/AP/NP remain inert. Verify Postgres unmeshed, app→Postgres plaintext path works under NP, and all existing workloads/targets/backups healthy. Do not delete anything else. If later rollback occurs after Task 10/11, follow those tasks' rollback order first.

**Completion gate:** PR merged; `weknora` Synced/Healthy; namespace label live; all five pods captured, Postgres SA `weknora-postgres`/HBONE, existing UIDs unchanged; AP/NP/backup/metrics/LAN/alerts/capacity pass; rollback recorded.

---

### Task 10: Retire `NetworkPolicy/weknora-postgres`

**Files:**
- Modify: `weknora/networkpolicies.yaml` (delete `NetworkPolicy/weknora-postgres` document; update header/comments)

**Interfaces:**
- Consumes: Task 9 verified; all five WeKnora pods captured over HBONE; `weknora-postgres-allow` accepted and covering all live Postgres flows (app SA 5432, self 5432/8000, operator 8000, prom-kp 9187); `NetworkPolicy/weknora-postgres` still present with temporary `15008` and link-local `8000` probe rules; backups/archiving healthy.
- Produces: only boundary `NetworkPolicy/weknora-frontend` remains in `weknora`; Postgres has one ingress policy layer (principal-only AuthorizationPolicy); header comments accurate; all flows unchanged.

- [x] **Step 1: Branch from latest `origin/main` and verify capture/flow preconditions.**

```bash
git fetch origin
git worktree add .worktrees/istio-phase2-weknora-np-retire -b feat/istio-phase2-weknora-np-retire origin/main
cd .worktrees/istio-phase2-weknora-np-retire
kubectl config current-context
kubectl -n weknora get pods -o json | jq -r '.items[] | [.metadata.name,.spec.serviceAccountName,(.metadata.annotations["ambient.istio.io/redirection"]//"missing")] | @tsv' | sort
AP_JSON=$(kubectl -n weknora get authorizationpolicy weknora-postgres-allow -o json)
NP_JSON=$(kubectl -n weknora get networkpolicy weknora-postgres -o json)
echo "$AP_JSON" | jq -r '([.status.conditions[]?|select(.type=="ZtunnelAccepted")|.status]|join(","))'
# Apply the complete AP_CHECK and NP_CHECK jq expressions from Task 7 Step 5 to these live $AP_JSON/$NP_JSON objects; both must print true before retirement.
kubectl -n weknora get pods -o json | jq -r '.items[] | [
  .metadata.name,.metadata.uid,.status.phase,
  ([.status.conditions[]?|select(.type=="Ready")|.status]|join(",")),
  ([.status.containerStatuses[]?|.name+"="+(.restartCount|tostring)]|sort|join(",")),
  ([.status.initContainerStatuses[]?|.name+"="+(.restartCount|tostring)]|sort|join(",")),
  .spec.serviceAccountName
] | @tsv' | sort > /tmp/phase2-weknora-pre-retirement.tsv
diff -u <(cut -f1-7 /tmp/phase2-weknora-before-capture.tsv) /tmp/phase2-weknora-pre-retirement.tsv
kubectl -n weknora get cluster weknora -o json | jq -r '[.status.phase,.status.readyInstances,([.status.conditions[]?|select(.type=="ContinuousArchiving" or .type=="LastBackupSucceeded")|.type+"="+.status]|join(","))] | @tsv'
kubectl -n weknora get endpointslice -l kubernetes.io/service-name=weknora-rw -o json | jq -r '.items[] | [.metadata.name, ([.endpoints[]? | select(.conditions.ready == true) | .targetRef.name] | join(","))] | @tsv'
```

Expected: all five pods captured; AP accepted and complete exact shape passes; all five pod names/UIDs/readiness and regular+native-init restart counts match `/tmp/phase2-weknora-before-capture.tsv`; Cluster healthy/ready 1 with backup conditions true; `weknora-rw` EndpointSlice has ready endpoint `weknora-1`; WAL archive timestamp after capture. Verify app/DB/operator/metrics flows via logs/alerts/targets and confirm kubelet probes/Ready/restart counts unchanged before deletion; stop if any failed.

- [x] **Step 2: Delete `NetworkPolicy/weknora-postgres` and update comments.**

Remove the entire `NetworkPolicy/weknora-postgres` document from
`weknora/networkpolicies.yaml`, keeping `NetworkPolicy/weknora-frontend`
unchanged. Update the file header and comments to say:

- `weknora-postgres` was retired after the Postgres capture; the CNPG
  Postgres now uses `AuthorizationPolicy/weknora-postgres-allow` as its only
  ingress policy layer. The temporary `15008` and link-local
  `169.254.7.127/32` -> `8000` probe rules were deleted with it; after
  retirement kubelet probes bypass ztunnel under the accepted link-local
  reach risk.
- `weknora-frontend` remains the boundary policy for the
  `bypass-inbound-capture` frontend; keep its from-all `8443`/probe rule and
  the frontend annotation/allow-all AuthorizationPolicy.
- All other WeKnora pods (app, docreader, valkey) remain AuthorizationPolicy-only.

Do not remove `NetworkPolicy/weknora-frontend` or any `AuthorizationPolicy`.

- [x] **Step 3: Assert, validate, commit, and open the PR.**

```bash
set -euo pipefail
test "$(grep -c '^kind: NetworkPolicy' weknora/networkpolicies.yaml)" = 1
test "$(yq '.metadata.name' weknora/networkpolicies.yaml)" = weknora-frontend
test -z "$(yq ea 'select(.kind=="NetworkPolicy" and .metadata.name=="weknora-postgres") | .metadata.name' weknora/networkpolicies.yaml 2>/dev/null || true)"
git add weknora/networkpolicies.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "feat(istio): retire WeKnora Postgres NetworkPolicy"
git push -u origin feat/istio-phase2-weknora-np-retire
gh pr create --base main --head feat/istio-phase2-weknora-np-retire \
  --title "feat(istio): retire WeKnora Postgres NetworkPolicy" \
  --body "Deletes NetworkPolicy/weknora-postgres after verified capture and principal-only weknora-postgres-allow; keeps weknora-frontend boundary NetworkPolicy. Spec/Plan: docs/superpowers/{specs,plans}/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces*"
```

Note: `yq` multi-doc assertions can be unreliable; the `grep -c '^kind: NetworkPolicy'` and `/metadata/name` checks are authoritative; if `yq` prints an error for no matches, use the grep count and a Python/jq multi-doc check rather than treating `no matches` as failure. Expected: one NetworkPolicy remains (`weknora-frontend`); validators pass; PR opened; wait for `weknora` app Synced/Healthy.

- [x] **Step 4: Post-merge live verification.**

```bash
kubectl -n argocd get application weknora -o jsonpath='{.status.sync.status}{"\t"}{.status.health.status}{"\n"}'
kubectl -n weknora get networkpolicy -o json | jq -r '.items[] | [.metadata.name, ([.spec.ingress[].ports[].port]|join(","))] | @tsv'
kubectl -n weknora get authorizationpolicy weknora-postgres-allow -o json | jq -r '([.status.conditions[]?|select(.type=="ZtunnelAccepted")|.status]|join(","))'
kubectl -n weknora get pods -o json | jq -r '.items[] | [
  .metadata.name,.metadata.uid,.status.phase,
  ([.status.conditions[]?|select(.type=="Ready")|.status]|join(",")),
  ([.status.containerStatuses[]?|.name+"="+(.restartCount|tostring)]|sort|join(",")),
  ([.status.initContainerStatuses[]?|.name+"="+(.restartCount|tostring)]|sort|join(",")),
  .spec.serviceAccountName
] | @tsv' | sort > /tmp/phase2-weknora-after-retirement-final.tsv
diff -u <(cut -f1-7 /tmp/phase2-weknora-before-capture.tsv) /tmp/phase2-weknora-after-retirement-final.tsv
```

Run Common recipes: in-scope targets (20/20; Postgres target up), both-replica alerts, CNPG health/backups plus WAL archive after retirement, ztunnel dump (Postgres HBONE SA `weknora-postgres`), app/frontend/DB flows, LAN frontend, capacity. Confirm all five pods retain baseline names/UIDs/readiness and regular+native-init restart counts and kubelet probes are healthy. Check no ztunnel denies (`allow policies exist, but none allowed`) and `IstioPolicyDenials` 0. Verify `NetworkPolicy` list in `weknora` is only `weknora-frontend`; other NPs unchanged (global 15 expected after retirement); no pod template changes.

Expected: `weknora` Synced/Healthy; only `weknora-frontend` NP remains; all five pods match baseline UID/readiness/restart inventory, Postgres Ready/probes and flows/backups/metrics/app/LAN/alerts unchanged; zero denies; no capacity breach.

- [x] **Step 5: Rollback.**

Revert this PR to restore `NetworkPolicy/weknora-postgres` with its inner rules, temporary `15008` rule, and link-local `169.254.7.127/32` -> `8000` probe rule; keep the namespace label and Postgres capture/AP in place. Verify the restored NP selects `cnpg.io/cluster: weknora`, inner/outer/probe rules are present, and flows/probes remain healthy. If later unmeshing WeKnora, restore this NP before removing the namespace label.

**Completion gate:** PR merged; `weknora` Synced/Healthy; only `weknora-frontend` NP remains in namespace; Postgres Ready/probes/flows/backups/targets/alerts/capacity verified; rollback recorded.

---

### Task 11: Remove WeKnora pod-level ambient labels

**Files:**
- Modify: `weknora/application.weknora-app.yaml`
- Modify: `weknora/application.weknora-valkey.yaml`
- Modify: `weknora/frontend.yaml`
- Modify: `weknora/istio-authorizationpolicies.yaml` (comment cleanup if stale)
- Modify: `weknora/networkpolicies.yaml` (comment cleanup if stale)

**Interfaces:**
- Consumes: Tasks 9–10 verified; namespace `weknora` ambient; all 5 pods captured (Postgres via namespace label, other 4 via both namespace+pod labels); `NetworkPolicy/weknora-postgres` retired; frontend boundary NP/annotation/allow-all intact; APs accepted.
- Produces: pod ambient labels removed from `weknora-app` (`app`, `docreader`), `weknora-valkey`, and `weknora-frontend` manifests; those four Deployments roll under the namespace label; Postgres unchanged; all five captured; frontend bypass annotation and boundary policy preserved; comments reflect final state.

- [x] **Step 1: Branch from latest `origin/main` and verify preconditions.**

```bash
git fetch origin
git worktree add .worktrees/istio-phase2-weknora-cleanup -b chore/istio-phase2-weknora-pod-labels origin/main
cd .worktrees/istio-phase2-weknora-cleanup
kubectl config current-context
kubectl -n argocd get application weknora weknora-app weknora-valkey -o json | jq -r '.items[] | [.metadata.name,.status.sync.status,.status.health.status] | @tsv'
kubectl get ns weknora -o json | jq -r '.metadata.labels["istio.io/dataplane-mode"]'
kubectl -n weknora get pods -o json | jq -r '.items[] | [.metadata.name,.metadata.uid,.spec.serviceAccountName,(.metadata.labels["istio.io/dataplane-mode"]//"-"),(.metadata.annotations["ambient.istio.io/redirection"]//"missing"),(.metadata.annotations["ambient.istio.io/bypass-inbound-capture"]//"-")] | @tsv' | sort
kubectl -n weknora get networkpolicy -o json | jq -r '.items[].metadata.name'
```

Expected: all three Apps Synced/Healthy; namespace ambient; all five pods captured (Postgres SA `weknora-postgres`, four other pod labels ambient, frontend `bypass-inbound-capture: true`); only `weknora-frontend` NP remains. Stop if not. Schedule this task during low activity: `weknora-app` and `weknora-valkey` use `Recreate` strategy, so expect brief WeKnora downtime during the rollout.

- [x] **Step 2: Remove pod ambient labels and stale comments from manifests.**

- `weknora/application.weknora-app.yaml`: remove `podLabels: {istio.io/dataplane-mode: ambient}` under `app` and `docreader`; update comments to say Namespace `weknora` provides ambient capture and the Postgres has dedicated SA `weknora-postgres` (no longer "CNPG stays unmeshed").
- `weknora/application.weknora-valkey.yaml`: remove `podLabels` ambient and update comment to namespace-level enrollment.
- `weknora/frontend.yaml`: remove `istio.io/dataplane-mode: ambient` from pod template labels; preserve labels `app.kubernetes.io/*`, annotation `ambient.istio.io/bypass-inbound-capture: "true"`, ServiceAccount `weknora-frontend`, nginx config, cert, Service, and all other fields; update the comment to say namespace enrollment with inbound-capture bypass.
- `weknora/istio-authorizationpolicies.yaml`: update header/comments to final state (all five captured; Postgres own SA; no CNPG-unmeshed wording); do not change rules/selectors.
- `weknora/networkpolicies.yaml`: update comments to final boundary-only state if any stale CNPG wording remains; do not change `weknora-frontend`.

Do not change `weknora/cluster.weknora.yaml` (it has no inherited ambient label; namespace label captures Postgres), do not touch `weknora-frontend` NP/allow-all, and do not add pod-level labels elsewhere.

- [x] **Step 3: Assert, validate, commit, and open the PR.**

```bash
set -euo pipefail
for f in weknora/application.weknora-app.yaml weknora/application.weknora-valkey.yaml; do
  test "$(yq -r '[.. | select(tag=="!!map" and has("podLabels")) | .podLabels["istio.io/dataplane-mode"] // ""] | map(select(. != "")) | length' "$f")" = 0
done
test "$(yq ea '[select(.kind=="Deployment" and .metadata.name=="weknora-frontend")] | length' weknora/frontend.yaml)" = 1
test -z "$(yq ea 'select(.kind=="Deployment" and .metadata.name=="weknora-frontend") | .spec.template.metadata.labels["istio.io/dataplane-mode"] // ""' weknora/frontend.yaml)"
test "$(yq ea 'select(.kind=="Deployment" and .metadata.name=="weknora-frontend") | .spec.template.metadata.annotations["ambient.istio.io/bypass-inbound-capture"]' weknora/frontend.yaml)" = true
test "$(yq ea 'select(.kind=="Deployment" and .metadata.name=="weknora-frontend") | .spec.template.spec.serviceAccountName' weknora/frontend.yaml)" = weknora-frontend
test "$(grep -c '^kind: NetworkPolicy' weknora/networkpolicies.yaml)" = 1
git add weknora/application.weknora-app.yaml weknora/application.weknora-valkey.yaml weknora/frontend.yaml weknora/istio-authorizationpolicies.yaml weknora/networkpolicies.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
set +e
sh .ci/validate-helm.sh > /tmp/phase2-helm-task11.log 2>&1
HELM_RC=$?
set -e
if [ "$HELM_RC" -ne 0 ]; then
  tail -80 /tmp/phase2-helm-task11.log
  grep -q 'immich/application.immich.yaml' /tmp/phase2-helm-task11.log || false
  # Only proceed if this is the known pre-existing local Helm 3.14.3 immich external-schema failure; otherwise stop.
fi
if [ "$HELM_RC" -eq 0 ]; then
git commit -m "chore(istio): remove WeKnora pod ambient labels"
else
SKIP=helm-validate git commit -m "chore(istio): remove WeKnora pod ambient labels"
fi
git push -u origin chore/istio-phase2-weknora-pod-labels
gh pr create --base main --head chore/istio-phase2-weknora-pod-labels \
  --title "chore(istio): remove WeKnora pod ambient labels" \
  --body "Removes pod-level ambient labels from WeKnora app/docreader, valkey, and frontend; namespace label keeps all WeKnora workloads captured. Preserves frontend bypass-inbound-capture annotation and boundary NetworkPolicy. Spec/Plan: docs/superpowers/{specs,plans}/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces*"
```

Expected: no pod ambient labels remain in these manifests; frontend annotation/SA preserved; one NP; `validate.sh`/`validate-pluto.sh` pass; repo hooks `weknora-extension-versions`/`weknora-frontend-template` pass (unaffected); `validate-helm.sh` passes or aborts on the documented local Helm 3.14.3 immich case (local coverage after the abort is missing; CI `validate-helm` must pass before merge); PR opened. Wait for merge, parent `weknora` and child `weknora-app`/`weknora-valkey` Apps Synced/Healthy, and all affected Deployments rolled out; Postgres pod remains untouched.

- [x] **Step 4: Post-merge live verification.**

```bash
kubectl -n argocd get application weknora weknora-app weknora-valkey -o json | jq -r '.items[] | [.metadata.name,.status.sync.status,.status.health.status] | @tsv'
kubectl -n weknora rollout status deploy/weknora-app --timeout=10m
kubectl -n weknora rollout status deploy/weknora-docreader --timeout=10m
kubectl -n weknora rollout status deploy/valkey --timeout=10m
kubectl -n weknora rollout status deploy/weknora-frontend --timeout=10m
kubectl -n weknora get pods -o json | jq -r '.items[] | [.metadata.name,.metadata.uid,.spec.serviceAccountName,(.metadata.labels["istio.io/dataplane-mode"]//"-"),(.metadata.annotations["ambient.istio.io/redirection"]//"missing"),(.metadata.annotations["ambient.istio.io/bypass-inbound-capture"]//"-"),(.metadata.annotations["cni.projectcalico.org/allowedSourcePrefixes"]//"none")] | @tsv' | sort
```

Run Common recipes: expected/KSM UID diff; both-replica namespace/alert checks; targets (`weknora/postgres` and all in-scope 20/20); ztunnel dump (5 WeKnora workloads HBONE; Postgres SA `weknora-postgres`); CNPG healthy/backups; app/docreader/valkey/frontend flows; LAN `weknora.k8s.somemissing.info`; frontend `bypass-inbound-capture` annotation present; only `weknora-frontend` NP; `ALERTS`/`IstioPolicyDenials` 0; capacity; VolSync mover pending/observed. Verify the four Deployment pods have new UIDs and are captured via namespace with no pod ambient label; Postgres pod UID unchanged and still captured. Verify `kubectl -n weknora get pods -l istio.io/dataplane-mode=ambient` returns none (except any external expectation; all WeKnora pods should have no pod ambient label).

Expected: four Deployments rolled; all five pods Running/captured via namespace label; no WeKnora pod ambient labels; frontend LAN and all flows healthy; backups/targets/alerts/capacity pass.

- [x] **Step 5: Rollback.**

Revert this PR: pod ambient labels are restored and the four Deployments roll; namespace label remains; capture remains safe either way. Verify rollouts, frontend bypass/NP, all flows/targets/alerts. Do not remove the namespace label unless Tasks 10/9 rollback sequence is followed (`NetworkPolicy/weknora-postgres` restored first, then namespace label).

**Completion gate:** PR merged; Apps Synced/Healthy; four Deployments rolled/captured via namespace; Postgres unchanged/captured; frontend boundary preserved; targets/backups/LAN/alerts/capacity verified; rollback recorded.

---

### Task 12: Final Phase 2 audit, runbook update, and close-out

**Files:**
- Modify: `docs/istio-ambient-runbook.md`
- Modify: `docs/superpowers/specs/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces-design.md` (Status: implemented)
- Modify: `docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-design.md` (status/phase handoff)

**Interfaces:**
- Consumes: Tasks 1–11 merged and live-verified; all Phase 2 labels/policies/SA cleanups complete; final audit commands and evidence collected; Phase 3 deferred.
- Produces: runbook final Phase 2 state, namespace-label behavior, WeKnora Postgres identity/policies, NP retirement, VolSync mover accounting, accepted limitations, rollback, validation commands, and Phase 3 handoff; high-level design/spec status updates; final audit evidence recorded.

- [x] **Step 1: Create the close-out worktree and run the final read-only Phase 2 audit.**

```bash
git fetch origin
git worktree add .worktrees/istio-phase2-closeout -b docs/istio-phase2-closeout origin/main
cd .worktrees/istio-phase2-closeout
test -f docs/superpowers/specs/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces-design.md
test -f docs/superpowers/plans/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces.md
kubectl config current-context
kubectl -n argocd get applications -o json | jq -r '.items[] | select(.status.sync.status!="Synced" or .status.health.status!="Healthy") | .metadata.name'
```

Verify with live commands and record exact dated output (never secrets/full config dump):

- Context `kubernetes-admin@kubernetes`; all Applications Synced/Healthy (`55` total expected; verify live, no unexpected drift).
- Namespaces `immich`, `weknora`, `thanos` labeled ambient; `default`, `monitoring`, `cnpg-system`, etc. remain unlabeled; count of namespace ambient labels = 3.
- Expected Running ambient set = all Running non-hostNetwork pods in the three labeled namespaces + the pod-labeled ambient pods outside them (default Vikunja/CNPG, projectcontour, monitoring, etc.), minus any explicit `none` (expected none); every expected pod has `redirection=enabled`; no `allowedSourcePrefixes`; all expected SAs/automount values unchanged; WeKnora Postgres SA `weknora-postgres`; `weknora-frontend` bypass annotation preserved.
- KSM on both `prom-kp` replicas: deduplicated `kube_namespace_labels{label_istio_io_dataplane_mode="ambient"}` = exactly the three namespaces; alert intent UID set equals live expected Running ambient UID set; alert captured/annotation UID set equals live captured UID set (run the Common recipes intent and captured queries on both replicas); `IstioPodNotCaptured` rule healthy/inactive, `ALERTS` 0; `IstioPolicyDenials`, `CNPG.*` (including `CNPGWALArchivingStalled`), `WeKnora*`, `PrometheusExt*`, `OtelCollector.*`, `AgentGateway.*`, and `AgentTraceConnector.*` rules healthy/quiet on both replicas.
- 32 AuthorizationPolicies all `ZtunnelAccepted=True`; zero AP source `ipBlocks`; `weknora-postgres-allow` has exactly app 5432, self 5432/8000, operator 8000, prom-kp 9187 and no from-less rule; `thanos-query-allow` retains from-less 9090; router AP principal-only; no paired inner+15008 in any NetworkPolicy.
- NetworkPolicies: `weknora/weknora-postgres` (including its temporary `15008` and `169.254.7.127/32` -> `8000` probe rules) absent; only 15 unrelated/boundary NPs remain (verify live; `weknora-frontend` retains 8443 boundary policy; no `default`/`immich`/`thanos` NPs; no live NetworkPolicy `ipBlock` rule remains).
- CNPG clusters `default`, `immich`, `weknora`, `woodpecker` healthy; weknora ready 1 with ContinuousArchiving/LastBackupSucceeded; RoleBindings `weknora`/`weknora-barman-cloud` only new SA subject; old weknora app SA denied all five named CNPG permissions; new SA allowed; record the SA-migration/capture timestamps and require WAL archiving (`cnpg_pg_stat_archiver_last_archived_time`) after them, Barman backup metric (`barman_cloud_cloudnative_pg_io_last_available_backup_timestamp`) >0 present, and a completed scheduled Backup object with `completionTime` after both transitions (wait for the next scheduled backup if needed; do not close on pre-migration evidence).
- Prometheus kp: active targets baseline 200 all health up (re-derive; no down targets), in-scope immich/weknora/thanos targets 20/20; remote-write failed/retried 0, queue fresh/pending; Thanos tenants `vmubtkube-a`/`ext` fresh/no warnings with `dedup=false`; trace-connector target/query/log path checked and any idle state recorded explicitly; historical instant query and store cache hits healthy; LAN `immich.apps.somemissing.info/api/server/ping`, `weknora.k8s.somemissing.info`, `thanos-query:9090/-/ready` pass.
- VolSync mover capture for all four ReplicationSources individually: `immich/immich`, `immich/postgres-data`, `weknora/valkey`, and `weknora/weknora-data-files`. For each, inspect a scheduled mover pod created after its namespace label; require observed captured (`redirection=enabled`) and completed `Succeeded`, or wait for the next 30-minute schedule and verify before closing Phase 2; record per-source evidence and do not close on a partial sample.
- ztunnel: every desired pod ready, CPU/memory/throttling within thresholds; no sustained breach; no unexplained denies; record counts/values.
- `default` confirmation: no namespace label, no source `ipBlocks`, no paired `15008` NP, existing default APs accepted/principal-only, no `default` manifest changes in Phase 2 PRs.

- [x] **Step 2: Update the runbook with final Phase 2 state and audit record.**

Update `docs/istio-ambient-runbook.md`:

- Intro/status: note Phase 2 completed on date; spec/plan links; namespace-label state now live for `immich`, `weknora`, `thanos`; `default` remains pod-level.
- Section 1: add namespace-label enrollment table (`immich` 5 pods, `weknora` 5 pods incl Postgres SA, `thanos` 15 pods; pod labels removed except immich CNPG residual), list current namespace labels count 3 and unmeshed namespaces/workloads; update dated final audit counts and VolSync movers.
- Section 2: add `weknora-postgres-allow` (4 rules), final 32 APs all accepted, zero ipBlocks; explain final NPs (15: `weknora-frontend` boundary + 14 unrelated from other namespaces; no `weknora-postgres`; no NP in default/immich/thanos); no paired inner+15008; `thanos-query` 9090 and router principal-only unchanged; WeKnora Postgres one-layer policy; frontend boundary policy retained.
- Section 4: update validation commands/expected values: namespace labels 3; KSM namespace labels query; alert intent/captured KSM UID sets; expected Running ambient set computed from labeled namespaces; 32 APs; 15 NPs; `weknora` SA/RoleBindings/full RBAC matrix/WAL/Barman/next-scheduled-backup checks; per-source VolSync mover accounting for all four ReplicationSources; trace-connector verification/idle note; `IstioPodNotCaptured`/`IstioPolicyDenials`/`CNPG.*`/`OtelCollector.*`/WeKnora/PrometheusExt alerts; keep post-Phase-1 audit historical markers.
- Section 6: add Phase 2 operational notes: namespace labels capture existing pods dynamically (istio-cni namespace informer) and future VolSync movers/CronJobs; removing pod labels rolls workloads; WeKnora Postgres SA immutable/RoleBinding pre-patch and single-instance restart; WeKnora Postgres NP retirement (including the temporary `15008` and `169.254.7.127/32` -> `8000` probe rules that were present during capture) and accepted link-local reach after deletion; frontend bypass boundary; immich CNPG residual pod label; capture alert namespace branch live; `default`/monitoring/cnpg-system labels deferred; update any stale "no namespace label"/"weknora CNPG unmeshed" statements while preserving historical rows with "(historical)".
- Section 7/8/9: annotate stale live-state statements as historical and point to section 10; update WeKnora unmeshed status; don't erase Phase 1 audit evidence.
- New section 10 "Phase 2 existing-namespace completion": scope/order, namespace labels and pod-label cleanup, WeKnora Postgres identity/SA migration/RoleBinding/RBAC, final policy matrix and NP retirement (including how the temporary link-local probe rule protected kubelet probes until retirement), audit evidence (dated exact counts/UIDs/targets/backups/VolSync/alerts/ztunnel capacity), accepted limitations (including the future CNPG-generated Job caveat for WeKnora: any operator Job carrying `cnpg.io/cluster: weknora` in the labeled namespace is captured and selected by `weknora-postgres-allow` with no matching inbound rule, so it stays fail-closed), rollback order/caveats, deferred follow-ups (`default` and Phase3 namespaces, monitoring/cnpg-system labels, app/docreader SA split).
- Use `rg` checks for stale phrases; do not leave claims that `immich`/`weknora`/`thanos` have no namespace labels or that WeKnora CNPG is unmeshed as current-state statements.

- [x] **Step 3: Update spec/high-level status and self-check docs.**

Set the Phase 2 spec status to `implemented (date)` and update the high-level design status to note Phases 0–2 complete (date), Phase 3 next, without rewriting its historical Phase 2 bullets. Optionally add a short status note to this plan (or leave execution checkboxes updated by the executor). From the close-out worktree created in Step 1, run:

```bash
git add docs/istio-ambient-runbook.md docs/superpowers/specs/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces-design.md docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-design.md
git diff --cached --check
rg -in 'no namespace.*labeled|no namespace is labeled|CNPG.*unmeshed|weknora.*unmeshed|Unmeshed.*Phase 1|21 AuthorizationPolicies|35 ambient' docs/istio-ambient-runbook.md || true
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "docs(istio): record Phase 2 existing-namespace completion"
git push -u origin docs/istio-phase2-closeout
gh pr create --base main --head docs/istio-phase2-closeout \
  --title "docs(istio): record Phase 2 existing-namespace completion" \
  --body "Updates runbook with final Phase 2 state/audit for immich/weknora/thanos namespace labels, WeKnora Postgres SA/SA split/NP retirement, validation, rollback, VolSync movers, and Phase 3 handoff. Spec/Plan: docs/superpowers/{specs,plans}/2026-12-23-istio-ambient-rollout-completion-phase-2-existing-namespaces*"
```

Expected: doc assertions; stale-pattern matches reviewed and only historical/marked contexts remain; validators pass; PR merged; root ArgoCD synced/healthy (docs are not deployed); Phase 2 close-out complete.

- [x] **Step 4: Rollback.**

Docs-only PR; reverting restores prior runbook/status text, no cluster effect. Do not alter already-verified cluster state for a docs rollback.

**Completion gate (Phase 2):**
- [x] Tasks 1–11 merged with isolated PRs and live verification records; no skipped gates.
- [x] `immich`, `weknora`, `thanos` Namespace labels ambient; `default` still pod-level; 0 ambient pod labels remain in `immich`/`weknora`/`thanos` manifests (except documented CNPG inherited-metadata residue is accepted, not present in manifest; live CNPG pod label may remain until natural recreation).
- [x] WeKnora Postgres has SA `weknora-postgres`, automount false, `spec.serviceAccountName` migrated, RoleBindings migrated and old app SA denied; AP accepted; `weknora-1` Ready with probes/restarts healthy; `NetworkPolicy/weknora-postgres` deleted; `weknora-frontend` boundary NP/annotation preserved.
- [x] 32 APs all `ZtunnelAccepted=True`; zero AP source `ipBlocks`; 15 live NPs only (including `weknora-frontend`); no paired inner+15008; `thanos-query` 9090 from-less and router principal-only; no `default` changes.
- [x] Both kp replicas: KSM namespace labels = 3; alert intent KSM UID set equals expected Running set; captured KSM UID set equals live captured set; `IstioPodNotCaptured`/`IstioPolicyDenials`/`CNPG.*`/`WeKnora*`/`PrometheusExt.*`/`OtelCollector.*`/trace-connector alerts healthy/quiet; active targets baseline 200/200 health up and in-scope 20/20 post-rollout; Thanos tenants fresh/no warnings/dedup=false; LAN checks pass.
- [x] WeKnora backups/archiving healthy with WAL archive/Barman metric after migration and capture and a successful scheduled backup completed after both transitions; VolSync mover capture observed/completed for all four ReplicationSources (`immich/immich`, `immich/postgres-data`, `weknora/valkey`, `weknora/weknora-data-files`); trace-connector path verified or explicitly idle; ztunnel 8/8 within capacity thresholds; no unexplained denies.
- [x] Runbook section 10 and status updates merged; accepted limitations/deferred Phase 3/monitoring/cnpg-system/`default` handoff recorded.

---

## Notes for the executor

- This plan assumes the Phase 1 artifact baseline on `origin/main` after PR #1922 and the post-Phase-1 docs/alert updates (`#1924`, `#1929`, `#1930`, `#1931`, `#1932`, etc.). Re-read `docs/istio-ambient-runbook.md` section 6 before live execution; the ztunnel drain/alert behavior changed on 2026-12-23 and `IstioPolicyDenials`/`CNPG*` alerts are new.
- The plan is deliberately phased so every namespace-label addition can be reverted without unmeshing all workloads while pod labels still exist; every pod-label cleanup can be reverted without touching the namespace label; and the WeKnora DB migration is ordered/pre-staged so the single-instance restart is bounded and RBAC/backup failures are caught immediately. Schedule Tasks 8–10 shortly after the daily 04:00Z `weknora-daily-backup`; Task 12 waits for the next scheduled Backup completed after both migrations, so timing near 04:00Z allows same-day close-out while WAL archiving is verified continuously.
- If live evidence contradicts any `Interfaces` assertion, stop and report rather than widening a policy, skipping a rollback precheck, or silently forcing a database restart.
