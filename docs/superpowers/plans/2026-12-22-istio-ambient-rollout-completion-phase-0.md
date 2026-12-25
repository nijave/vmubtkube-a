# Istio ambient roll-out completion — Phase 0 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Finish the in-flight ambient enrollments and add the Phase 0 guard rails from the roll-out completion design: enroll both Thanos memcached caches, remove Immich's rollout-only CNPG restart annotation, add a capture alert driven only by declared intent, make new nodes register with the Istio ambient not-ready taint, and reconcile the runbook with the live state and the design's decision rules.

**Architecture:** Phase 0 keeps the current pod-level enrollment model and changes no Istio or Calico policy for existing workloads. The two remaining Thanos memcached caches are enrolled through the chart's `podLabels` using the already-live pre-staged ALLOW policies and ambient-scoped transitional NetworkPolicies. Immich's CNPG annotation is removed without triggering a rollout. The capture alert uses kube-state-metrics labels/annotations (bounded allowlists) to compare declared intent (pod or namespace `istio.io/dataplane-mode: ambient`, minus pod `none` opt-outs) with the `ambient.istio.io/redirection: enabled` annotation istio-cni writes on captured pods. New-node provisioning adds `--register-with-taints=cni.istio.io/not-ready:NoSchedule` for istiod's existing untaint controller, and a final docs PR records the Phase 0 audit and removes the old namespace/pod enrollment contradiction. Phases 1–4 are out of scope; per the design each gets its own spec and plan.

**Tech Stack:** Istio 1.32.2 ambient (ztunnel, AuthorizationPolicy, istio-cni), Kubernetes 1.37.3, Calico 3.33.1 IPIP, CloudNativePG 1.31.0, ArgoCD Applications, Helm (`cloudpirates/memcached` 0.14.15, `kube-prometheus-stack` 96.9.1 / kube-state-metrics 2.21.0), Prometheus/promtool, kubeconform, pluto, yq, jq.

**Spec:** `docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-design.md`

> **Status (2026-12-22):** all five tasks are complete and live-verified; the Phase 0 audit is recorded in `docs/istio-ambient-runbook.md`.

> **State note:** the design's opening "27 of 267" figure and its pre-PR-4 wording predate Thanos plan PR 4 (#1850). Use the live counts in this plan and the post-Tasks-1–4 audit in Task 5 as the authoritative Phase 0 state.

## Global Constraints

- **Scope is Phase 0 only.** Implement the design's Phase 0 bullets: Thanos ingestors/memcached/audit (`docs/superpowers/plans/2026-12-21-istio-thanos.md` PRs 4–6; PR 4 is already merged and verified here as a precondition), CNPG/Immich restart-annotation cleanup (CNPG is already done), the capture alert, the new-node kubelet taint, and the runbook alignment. Phases 1–4, namespace labels, new enrollments, new ServiceAccounts, waypoints, L7 policy, sidecars, `PeerAuthentication`, Gateway API, and egress policy are out of scope. The design says each phase gets its own spec and plan.
- **One PR per task.** Branch each task from current `origin/main` in an isolated worktree; open its PR, and do not start the next task until the previous PR is merged, ArgoCD is Synced/Healthy, and live verification passes. Exception: Task 4 edits the local-only `~/Documents/workspace/infra/k8s` repository, which has no remote; commit locally only and record the commit in the final runbook task/PR description. Never combine tasks in one PR.
- **Git hygiene:** preserve unrelated working-tree changes; use an isolated worktree; stage explicit paths only; never use blanket `git add`; never push to `main`. The design doc and this plan must be merged before implementation task 1 (assert both exist at task start).
- **Current state / preconditions at plan time (2026-12-22):** Thanos PR 4 is merged (#1850): all 5 `thanos-receive-ingestor-default` pods are ambient with SA `thanos-receive-ingestor` and automount false. Both Thanos memcached pods are still unmeshed, with their 2 AuthorizationPolicies and 2 transitional NetworkPolicies pre-staged and `ZtunnelAccepted=True`. CNPG `default` has its rollout-only `kubectl.kubernetes.io/restartedAt` annotation removed in Git and live; Immich `immich/cluster.immich.yaml` still carries `kubectl.kubernetes.io/restartedAt: "2026-12-21T05:18:39Z"` and its comment. There are 33 ambient-labeled pods (32 Running + the completed Vikunja bootstrap hook), no namespace carries `istio.io/dataplane-mode: ambient`, and all Running ambient pods carry `ambient.istio.io/redirection: enabled`. Pod counts are dated observations at HPA minimums (query 2–5, router 2–10, store 2–5); a higher live count from normal autoscaling is not a baseline failure, so re-audit the live inventory and verify capture by full UID set rather than treating a fixed number as invariant. If a non-count baseline differs, stop and report rather than adapting policy or labels.
- **Policy rules stay as designed (no policy changes in Phase 0):** one ingress policy layer per workload; do not create/modify/delete AuthorizationPolicies or NetworkPolicies in this phase; never label a namespace in Phase 0; never add IP rules or pair an inner port with `15008` in NetworkPolicy; remember mesh-wide `AuthorizationPolicy/allow-nothing` in `istio-system` makes an enrolled workload deny by default, so never remove an ALLOW policy while its workload remains ambient. Keep `workloadSourceSpoofing` at its default and do not add `cni.projectcalico.org/allowedSourcePrefixes`.
- **Validation gates:** stage explicit files (`git add <path>...`) before validators so untracked files enter `git ls-files`; run `sh .ci/validate.sh` and `sh .ci/validate-pluto.sh` for every manifest change, `sh .ci/validate-helm.sh` for Helm values changes, and `sh .ci/validate-prom-rules.sh` for rule changes. Local Helm 3.14.3 has a known pre-existing failure only on untouched `immich/application.immich.yaml`; if that is the only failure, record the output and rely on CI `validate-helm` (use `SKIP=helm-validate` locally only for that known failure). Run `yq`/`jq` assertions on exact values. Capture actual command output in PR descriptions.
- **No secrets / safe evidence:** never print, save, or paste workload certificates, private keys, tokens, or Secret values. Never print the full ztunnel `config_dump` (it contains workload certificates); filter it with `jq` to names/namespaces/ServiceAccounts/protocols only. Probe Jobs, where used, must be Job-owned with never-true readinessGates, `automountServiceAccountToken: false`, bounded deadlines, and foreground cleanup (helper in `docs/superpowers/plans/2026-12-20-istio-ambient.md`, "Temporary probe Job helper"). Record the actual denial layer (destination ztunnel policy log vs Calico), never assume it.
- **Rollback order:** reverse of the design's order. Unenroll/remove manifests first and wait for rollouts before removing any policy or Istio component; keep pre-staged policies until every workload that depends on them is unmeshed. Reverting an ALLOW policy while its workload is ambient denies traffic instead of restoring default-allow; reverting Task 3 removes the alert and KSM metrics without changing traffic; Task 4 only affects nodes provisioned after the change; Task 5 is docs-only.

## Review Focus

1. **Capture alert misses an uncaptured pod or false-fires on expected state:** intent comes only from the pod label or a namespace label (with pod `istio.io/dataplane-mode: none` opt-out), never from a pre-staged policy; the alert must fire for Running non-hostNetwork pods lacking `ambient.istio.io/redirection=enabled` and stay quiet for captured pods, hostNetwork pods, completed pods, opted-out pods, and policy-only pre-staged workloads. Pinned in Task 3 by promtool unit tests (including duplicate kube-state-metrics scrape series) and by post-merge live queries (`ALERTS` empty, rule healthy). Accepted Phase 0 limitation: a chart upgrade that drops a pod's last ambient label also removes the declared intent, so the alert cannot see that pod; namespace labeling in design Phases 2–3 closes the gap for candidate namespaces, and the runbook records the residual risk (a static selector list is deferred to a later phase, notably for `media`).
2. **KSM metric source / alert wiring drifts or adds unbounded cardinality:** a wrong values key (`metricAnnotationsAllowList` vs `metricLabelsAllowlist`) or flag format leaves the alert blind; the `.ci` unit test does not catch live KSM flags. Pinned in Task 3 by manifest `yq` assertions (including the remote-write drop), `validate-helm`, live KSM Deployment args, live complete-expression and per-replica Prometheus queries, and the remote-write drop for the new labels/annotations metrics.
3. **Thanos memcached enrollment breaks store→cache HBONE, scraping, or ztunnel capacity:** the chart `podLabels` change must preserve chart ServiceAccounts/automount false, live NetworkPolicies and AuthorizationPolicies must match the committed pre-staged selectors/sources/ports, store→memcached `11211` must move to HBONE under the pre-staged principal policy while plaintext/wrong-SA probes are denied, Prometheus scrape stays `up == 1` for both targets, store cache requests/hits and historical reads stay healthy, tenant samples stay fresh with no partial-response warnings, and ztunnel CPU stays below its 500m limit on every node (router→ingestors already carries ~22–24 GB/h; PR 4 is merged). Pinned in Task 1 by policy preflight, rollout/identity/flow checks, cache/historical/freshness assertions, approved negative probes with cleanup, Prometheus/query checks, and ztunnel resource checks.
4. **Immich restart-annotation removal causes an unintended CNPG rollout or is undone by selfHeal:** CNPG checks `kubectl.kubernetes.io/restartedAt` only when present on the Cluster; removing it must leave pod UIDs/creation timestamps unchanged, Cluster healthy/readyInstances 2, replication streaming, and captured pods annotated. Pinned in Task 2 by manifest assertions, before/after pod UID diff, ArgoCD Application `immich` Synced/Healthy at the merge revision, and live Cluster/replication checks.
5. **New-node taint is wrong or the runbook keeps the stale namespace/pod rule:** wrong flag syntax/quoting, a missing istiod untaint controller/RBAC, missing ztunnel/istio-cni tolerations, tainting the bootstrap node (a fresh `kubeadm init` has no istiod yet to remove the taint and CoreDNS/ArgoCD/istiod would never schedule), or a kubelet taint that conflicts with control-plane registration would break future node joins; stale runbook text would reintroduce the old "namespace only after every pod has an ALLOW policy" rule. Pinned in Task 4 by `bash -n`, exact `grep -F` assertions for both bootstrap and non-bootstrap branches, live istiod env/RBAC checks and unchanged existing node taints, and in Task 5 by live-audit recording plus `rg` checks for the removed stale phrases and required new content. New-node join verification itself remains a design Phase 4 check.

---

### Task 1: Enroll both Thanos memcached caches (Thanos plan PR 5)

**Files:**
- Modify: `application.thanos-caching-bucket.yaml`
- Modify: `application.thanos-index-cache.yaml`

**Interfaces:**
- Consumes: live pre-staged `AuthorizationPolicy/thanos-caching-bucket-memcached-allow`, `AuthorizationPolicy/thanos-index-cache-memcached-allow`, `NetworkPolicy/thanos-caching-bucket-memcached`, `NetworkPolicy/thanos-index-cache-memcached` in `thanos`; ambient `thanos-store`; `cloudpirates/memcached` 0.14.15 top-level `valuesObject.podLabels`; existing chart ServiceAccounts `caching-bucket-memcached` and `index-cache-memcached` (automount false).
- Produces: both memcached Deployments/pods ambient, carrying `istio.io/dataplane-mode: ambient` from chart `podLabels`; store→both caches on `11211` over HBONE with source `cluster.local/ns/thanos/sa/thanos-store`; Task 5 consumes the final live state and audit.

- [x] **Step 1: Branch from latest `origin/main` and verify the Phase 0 preconditions**

```bash
git fetch origin
git worktree add .worktrees/istio-thanos-enroll-memcached -b feat/istio-thanos-enroll-memcached origin/main
cd .worktrees/istio-thanos-enroll-memcached
git branch --show-current
test -f docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-design.md
test -f docs/superpowers/plans/2026-12-22-istio-ambient-rollout-completion-phase-0.md
kubectl -n thanos get pods -l app.kubernetes.io/name=memcached -o wide --show-labels
kubectl -n thanos get pods -l app.kubernetes.io/name=memcached -o json \
  | jq -r '.items[] | [.metadata.name, .spec.serviceAccountName, (.spec.automountServiceAccountToken|tostring), (.metadata.labels["istio.io/dataplane-mode"] // "none")] | @tsv'
helm show values oci://registry-1.docker.io/cloudpirates/memcached --version 0.14.15 2>/dev/null | sed -n '/podLabels/,+3p'
kubectl -n thanos get networkpolicy thanos-caching-bucket-memcached thanos-index-cache-memcached -o json \
  | jq -r '.items[] | [.metadata.name, (.spec.podSelector.matchLabels["istio.io/dataplane-mode"] // "none"), ([.spec.ingress[].ports[]? | (.port|tostring)] | join(","))] | @tsv'
kubectl -n thanos get authorizationpolicy thanos-caching-bucket-memcached-allow thanos-index-cache-memcached-allow -o json \
  | jq -r '.items[] | .metadata.name as $n | .spec.rules[] | [$n, ((.from[]?.source.principals // .from[]?.source.ipBlocks) | join(",")), ([.to[]?.operation.ports[]?] | join(","))] | @tsv'
kubectl -n thanos get authorizationpolicy thanos-caching-bucket-memcached-allow thanos-index-cache-memcached-allow -o json \
  | jq -r '(.items // [.])[] | [.metadata.name, (.status.conditions[]? | select(.type=="ZtunnelAccepted") | .status)] | @tsv'
kubectl -n thanos get pods -l app.kubernetes.io/component=object-store-gateway -o json \
  | jq -r '.items[] | [.metadata.name, .spec.serviceAccountName, (.spec.automountServiceAccountToken|tostring), (.metadata.labels["istio.io/dataplane-mode"] // "none"), (.metadata.annotations["ambient.istio.io/redirection"] // "missing")] | @tsv'
kubectl -n thanos get pods -l app.kubernetes.io/instance=thanos-receive-ingestor-default -o json \
  | jq -r '.items[] | [.metadata.name, .spec.serviceAccountName, (.spec.automountServiceAccountToken|tostring), (.metadata.labels["istio.io/dataplane-mode"] // "none")] | @tsv'
kubectl -n istio-system top pods -l app=ztunnel
```

Expected: branch is `feat/istio-thanos-enroll-memcached`; spec and plan exist; exactly two memcached pods, non-ambient, SAs `caching-bucket-memcached` and `index-cache-memcached`, automount `false`; chart 0.14.15 values expose top-level `podLabels` (empty by default), confirming the values key used in Step 2. The live pre-staged NetworkPolicies each select `istio.io/dataplane-mode=ambient`, allow `15008` (store labels), `9150` (monitoring Prometheus or link-local), and `11211` only from link-local `169.254.7.127/32`; the live AuthorizationPolicies each allow principal `cluster.local/ns/thanos/sa/thanos-store` on `11211` and `192.168.224.0/20` on `9150`, and both show `ZtunnelAccepted=True`. Compare the live policy shapes to `thanos/networkpolicies.yaml` and `thanos/istio-authorizationpolicies.yaml`; if a live policy is missing, drifted, or has a different selector/source/port, stop and report before enrolling. Every current store pod has SA `thanos-store`, automount `false`, label `istio.io/dataplane-mode=ambient`, and annotation `ambient.istio.io/redirection=enabled`; all 5 Thanos receive-ingestor pods are ambient with SA `thanos-receive-ingestor` and automount `false` (PR 4 merged); every ztunnel pod is well below its `500m` CPU limit (observed max 125m at plan time; record the actual values). If any precondition differs, stop and report instead of changing policy/labels.

- [x] **Step 2: Add `podLabels` to both memcached Applications**

In `application.thanos-caching-bucket.yaml` under `spec.source.helm.valuesObject` add:

```yaml
        podLabels:
          istio.io/dataplane-mode: ambient
```

In `application.thanos-index-cache.yaml` under `spec.source.helm.valuesObject` add the same top-level key:

```yaml
        podLabels:
          istio.io/dataplane-mode: ambient
```

Preserve `service`, `config`, `resources`, `pdb`, `metrics`, release names, chart version, and existing ServiceAccount settings. Do not change chart version or ServiceAccount configuration; the chart already sets `automountServiceAccountToken: false` on these pods. The full procedure and probe details are in `docs/superpowers/plans/2026-12-21-istio-thanos.md` Task 5.

- [x] **Step 3: Assert, validate, commit, and open PR 5**

```bash
set -euo pipefail
git add application.thanos-caching-bucket.yaml application.thanos-index-cache.yaml
git diff --cached --check
test "$(yq '.spec.source.helm.valuesObject.podLabels["istio.io/dataplane-mode"]' application.thanos-caching-bucket.yaml)" = ambient
test "$(yq '.spec.source.helm.valuesObject.podLabels["istio.io/dataplane-mode"]' application.thanos-index-cache.yaml)" = ambient
sh .ci/validate.sh
sh .ci/validate-pluto.sh
# If validate-helm exits non-zero SOLELY on the known pre-existing local Helm
# 3.14.3 failure on untouched immich/application.immich.yaml, record its output,
# then run the commit with `SKIP=helm-validate git commit ...`; CI validate-helm
# is authoritative. Do not continue past any other failure.
sh .ci/validate-helm.sh
git commit -m "feat(istio): enroll Thanos memcached caches in ambient mode"
git push -u origin feat/istio-thanos-enroll-memcached
gh pr create --base main --head feat/istio-thanos-enroll-memcached \
  --title "feat(istio): enroll Thanos memcached caches in ambient mode" \
  --body "Adds chart podLabels istio.io/dataplane-mode=ambient to the caching-bucket and index-cache memcached Applications. Both caches keep their existing chart ServiceAccounts and automount=false; store->memcached 11211 becomes HBONE with principal thanos-store under the pre-staged AuthorizationPolicies/NetworkPolicies; metrics/probes preserved. Spec: docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-design.md; Thanos plan: docs/superpowers/plans/2026-12-21-istio-thanos.md Task 5"
```

Expected: `valuesObject.podLabels` is `ambient` on both; validators pass (or the documented local known Helm-only failure is recorded); the chart renders the pod template ambient label.

- [x] **Step 4: Post-merge live verification for PR 5**

Wait for ArgoCD apps `thanos-bucket-memcached` and `thanos-index-memcached` to Sync, then both Deployments to finish rolling out. Verify:

```bash
kubectl -n thanos rollout status deploy/caching-bucket-memcached --timeout=10m
kubectl -n thanos rollout status deploy/index-cache-memcached --timeout=10m
kubectl -n thanos get pods -l app.kubernetes.io/name=memcached -o wide --show-labels
kubectl -n thanos get pods -l app.kubernetes.io/name=memcached -o json \
  | jq -r '.items[] | [.metadata.name, .spec.serviceAccountName, (.spec.automountServiceAccountToken|tostring), .metadata.labels["istio.io/dataplane-mode"], (.metadata.annotations["ambient.istio.io/redirection"] // "missing"), (.metadata.annotations["cni.projectcalico.org/allowedSourcePrefixes"] // "none")] | @tsv'
ZT=$(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
kubectl -n istio-system port-forward "pod/$ZT" 15000:15000 >/tmp/ztunnel-portforward.log 2>&1 &
ZTPF=$!
sleep 1
curl -fsS http://127.0.0.1:15000/config_dump \
  | jq -r '.workloads[] | select(.namespace=="thanos" and (.serviceAccount|test("memcached"))) | [.name, .serviceAccount, .protocol] | @tsv'
kill "$ZTPF"
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=5m --tail=500 \
  | grep -E 'dst[.]identity="spiffe://cluster[.]local/ns/thanos/sa/(caching-bucket-memcached|index-cache-memcached)"|allow policies exist, but none allowed' \
  | tail -100
kubectl -n thanos get pods -l app.kubernetes.io/component=object-store-gateway -o name
kubectl -n thanos logs -l app.kubernetes.io/component=object-store-gateway --since=10m --tail=200
kubectl -n monitoring port-forward svc/prom-kp-prometheus 19090:9090 >/tmp/prom-pf.log 2>&1 &
PROMF=$!
sleep 1
curl -fsSG 'http://127.0.0.1:19090/api/v1/query' --data-urlencode 'query=up{pod=~"(caching-bucket-memcached|index-cache-memcached).*"}' \
  | jq -r '.data.result[] | [.metric.pod, .value[1]] | @tsv'
curl -fsSG 'http://127.0.0.1:19090/api/v1/query' \
  --data-urlencode 'query=count(up{pod=~"(caching-bucket-memcached|index-cache-memcached).*"} == 1)' \
  | jq -r '.status, (.data.result[0].value[1] // "missing")'
Q=$(kubectl -n thanos get svc thanos-query -o jsonpath='{.spec.clusterIP}')
curl -fsSG "http://${Q}:9090/api/v1/query" --data-urlencode 'query=up{cluster="vmubtkube-a"}' | jq -r '.status, (.data.result|length)'
curl -fsSG "http://${Q}:9090/api/v1/query" --data-urlencode 'query=up{cluster="ext"}' | jq -r '.status, (.data.result|length)'
curl -fsSG "http://${Q}:9090/api/v1/query" --data-urlencode 'query=up{cluster="docker01"}' | jq -r '.status, (.data.result|length)'
curl -fsSG "http://${Q}:9090/api/v1/query" \
  --data-urlencode 'query=time() - max by (cluster) (timestamp(up{cluster=~"vmubtkube-a|ext|docker01"}))' \
  | jq -r '.status, (.warnings // []), (.data.result[] | [.metric.cluster, .value[1]] | @tsv)'
curl -fsSG "http://${Q}:9090/api/v1/query" --data-urlencode 'query=up' \
  --data-urlencode "time=$(date -u -d '24 hours ago' +%s)" \
  | jq -r '.status, (.warnings // []), (.data.result|length)'
curl -fsSG "http://${Q}:9090/api/v1/query" \
  --data-urlencode 'query=sum by (pod) (increase(thanos_store_bucket_cache_operation_hits_total[1h]))' \
  | jq -r '.status, (.data.result[] | [.metric.pod, .value[1]] | @tsv)'
curl -fsSG "http://${Q}:9090/api/v1/query" \
  --data-urlencode 'query=sum by (pod) (increase(thanos_store_index_cache_hits_total[1h]))' \
  | jq -r '.status, (.data.result[] | [.metric.pod, .value[1]] | @tsv)'
kill "$PROMF"
kubectl -n istio-system top pods -l app=ztunnel
```

Expected: both Deployments finish; both pods are ambient, use the existing memcached SAs, automount `false`, carry `ambient.istio.io/redirection=enabled` and no `allowedSourcePrefixes`; ztunnel dump lists both caches with `protocol: HBONE` and the expected ServiceAccounts; ztunnel logs/access evidence show `thanos-store` allowed to the memcached destination identities on `11211`; every current store pod logs no cache/HBONE/auth errors. The memcached `up` query lists exactly the two cache pods with value `1`, and `count(up{...} == 1)` returns status `success` and value `2`; a zero or missing target is a failure—do not treat an `up` series existence check as healthy. All three tenant queries return data and no `warnings`; `time() - max by (cluster) (timestamp(up{cluster=~...}))` shows all three clusters fresher than 600 seconds (10 minutes), with no partial-response warnings; a historical instant query 24 hours old returns `success` with data and no warnings (data older than ingestor retention exists for this cluster); every current store pod has nonzero bucket and index cache hit increases over 1h (run representative queries and wait one scrape if counters are still cold), with requests/hits increasing across two samples and no cache errors. ztunnel CPU stays below the 500m limit on every node with normal memory/restarts. Before any negative probe, assert the cluster context and get explicit human approval: run `kubectl config current-context` (expected `kubernetes-admin@kubernetes`) and confirm `kubectl get nodes -o json | jq -r '.items[].metadata.name'` contains `vmubtkube-a01`; prepare the exact Job manifests from the helper and present them for approval of the temporary live mutation before applying anything. Run the three negative probes from `docs/superpowers/plans/2026-12-21-istio-thanos.md` Task 5 Step 4 exactly (wrong-SA ambient store labels → `11211` denied with destination ztunnel evidence; plaintext store labels → `11211` denied at Calico with no ztunnel log expected; non-monitoring source → `9150` denied at Calico), using the Job helper with cleanup on interruption (delete probe Jobs by label in a trap) and after each probe; treat failed scheduling, image pull, or command execution as an inconclusive probe result and fix/rerun rather than recording a denial; verify capture state (pods ambient/annotated; if the Task 3 alert is already deployed, `ALERTS` empty) before probes and confirm no probe Jobs remain in a final `kubectl -n thanos get jobs,pods` inventory.

- [x] **Step 5: Rollback instructions**

Revert PR 5's `podLabels` additions in both Application manifests (or `git revert` the PR), wait for both Deployments to roll back with unmeshed pods, and verify store→memcached plaintext `11211` works while AuthorizationPolicies are inert and the NetworkPolicies no longer select the unmeshed cache pods; memcached metrics/probes and Thanos query reads must still work. Re-run the same `up == 1` (both targets), tenant freshness/no-warnings, historical read, and store cache-hit/error checks after rollback, not just the plaintext connection check. Keep the pre-staged Task 1 policies from the Thanos plan until every dependent Thanos workload is unmeshed; under mesh-wide default deny do not remove a sole ALLOW policy while its workload remains ambient. Do not touch the chart ServiceAccounts.

**Completion gate:** PR 5 merged; ArgoCD Synced; both memcached Deployments ambient with existing SAs and automount false; ztunnel HBONE entries; store→cache traffic, Prometheus targets, probes, and tenant queries verified; negative probes denied with the recorded layer; no probe Jobs remain; ztunnel CPU below 500m on all nodes.

---

### Task 2: Remove Immich CNPG rollout-only restart annotation

**Files:**
- Modify: `immich/cluster.immich.yaml`

**Interfaces:**
- Consumes: live `Cluster/immich` healthy with 2 ambient CNPG pods, SA `immich`, `ambient.istio.io/redirection=enabled`, and `kubectl.kubernetes.io/restartedAt: "2026-12-21T05:18:39Z"` on both the manifest and live Cluster.
- Produces: `immich/cluster.immich.yaml` without `kubectl.kubernetes.io/restartedAt` (same pattern as CNPG `default`, already cleaned up); live Cluster keeps its existing pods (no recreation) and remains healthy/streaming.

- [x] **Step 1: Branch from latest `origin/main` and capture the Immich baseline**

```bash
git fetch origin
git worktree add .worktrees/istio-immich-annotation-cleanup -b chore/istio-immich-annotation-cleanup origin/main
cd .worktrees/istio-immich-annotation-cleanup
git branch --show-current
kubectl -n argocd get application immich -o jsonpath='{.status.sync.status}{"\t"}{.status.health.status}{"\n"}'
kubectl -n immich get cluster immich -o jsonpath='{.metadata.annotations.kubectl\.kubernetes\.io/restartedAt}{"\n"}{.status.phase}{"\t"}{.status.readyInstances}{"\t"}{.status.currentPrimary}{"\n"}'
kubectl -n immich get pods -l cnpg.io/cluster=immich -o json \
  | jq -r '.items[] | [.metadata.name, .metadata.uid, .metadata.creationTimestamp] | @tsv' | sort | tee /tmp/immich-cnpg-pods-before.txt
kubectl -n immich get pods -l cnpg.io/cluster=immich -o json \
  | jq -r '.items[] | [.metadata.name, .spec.serviceAccountName, (.metadata.labels["istio.io/dataplane-mode"] // "none"), (.metadata.annotations["ambient.istio.io/redirection"] // "missing"), .status.containerStatuses[0].ready] | @tsv'
kubectl -n immich get pods --show-labels | head -20
```

Expected: ArgoCD Application `immich` is Synced/Healthy; Cluster annotation is `2026-12-21T05:18:39Z`; Cluster phase healthy, readyInstances `2`, currentPrimary set; two CNPG pods with SA `immich`, ambient label, `redirection=enabled`, Ready; no unrelated rollout in progress among the CNPG instance pods (CNPG manages the Cluster and its instance pods, not a StatefulSet). If Application `immich` is not Synced/Healthy or the CNPG pods are not stable/Ready, wait or stop and report; do not capture a moving baseline. (`immich/cluster.immich.yaml` is synced by Application `immich` with `path: immich/`, not by the root Application, which does not recurse.)

- [x] **Step 2: Remove the annotation and its stale comment from `immich/cluster.immich.yaml`**

In the `Cluster/immich` `metadata.annotations`, delete the comment block about bumping the timestamp and delete `kubectl.kubernetes.io/restartedAt: "2026-12-21T05:18:39Z"`, preserving `argocd.argoproj.io/sync-options: Prune=confirm` and every other annotation. Update the `inheritedMetadata` comment so it no longer refers to a `restartedAt` annotation above; replace it with:

```yaml
  # Enroll both CNPG instance pods in Istio ambient mode. CNPG inheritedMetadata
  # labels are patched onto existing pods in place and are applied at creation to
  # new pods; pods were recreated when enrolled so CNI captured them at creation.
  inheritedMetadata:
    labels:
      istio.io/dataplane-mode: ambient
```

Do not change `instances`, `serviceAccountName`, `imageName`, `postgresql`, plugins, backups, or any other field. As with CNPG `default`, removing the annotation does not trigger a CNPG rollout because CNPG checks `restartedAt` only when present on the Cluster; pods retain their existing annotation.

- [x] **Step 3: Assert, validate, commit, and open the PR**

```bash
set -euo pipefail
yq ea 'select(.kind=="Cluster" and .metadata.name=="immich") | [.metadata.annotations["argocd.argoproj.io/sync-options"], (.metadata.annotations["kubectl.kubernetes.io/restartedAt"] // "")] | @tsv' immich/cluster.immich.yaml
test -z "$(yq ea 'select(.kind=="Cluster" and .metadata.name=="immich") | .metadata.annotations["kubectl.kubernetes.io/restartedAt"] // ""' immich/cluster.immich.yaml)"
test "$(yq ea 'select(.kind=="Cluster" and .metadata.name=="immich") | .spec.inheritedMetadata.labels["istio.io/dataplane-mode"]' immich/cluster.immich.yaml)" = ambient
git add immich/cluster.immich.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "chore(istio): remove rollout-only Immich CNPG restart annotation"
git push -u origin chore/istio-immich-annotation-cleanup
gh pr create --base main --head chore/istio-immich-annotation-cleanup \
  --title "chore(istio): remove rollout-only Immich CNPG restart annotation" \
  --body "Removes the kubectl.kubernetes.io/restartedAt annotation (and its stale comment) from Cluster/immich after the enrollment rollout, mirroring the CNPG default cleanup. No pod recreation expected; the ambient inheritedMetadata label, dedicated SA, and replication setup are unchanged. Spec: docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-design.md"
```

Expected: annotation absent from the manifest (second command exits 0), `argocd.argoproj.io/sync-options` remains `Prune=confirm`, ambient label remains, validators pass, staged diff clean.

- [x] **Step 4: Post-merge verification (no pod recreation)**

Wait for ArgoCD Application `immich` to Sync and be Synced/Healthy at the merge revision (also confirm the root Application is healthy), then verify:

```bash
kubectl -n argocd get application immich -o jsonpath='{.status.sync.status}{"\t"}{.status.health.status}{"\n"}'
kubectl -n immich get cluster immich -o jsonpath='{.metadata.annotations.kubectl\.kubernetes\.io/restartedAt}{"\n"}'
kubectl -n immich get pods -l cnpg.io/cluster=immich -o json \
  | jq -r '.items[] | [.metadata.name, .metadata.uid, .metadata.creationTimestamp] | @tsv' | sort > /tmp/immich-cnpg-pods-after.txt
diff -u /tmp/immich-cnpg-pods-before.txt /tmp/immich-cnpg-pods-after.txt
kubectl -n immich get cluster immich -o jsonpath='{.status.phase}{"\t"}{.status.readyInstances}{"\t"}{.status.currentPrimary}{"\n"}'
primary=$(kubectl -n immich get cluster immich -o jsonpath='{.status.currentPrimary}')
kubectl -n immich exec "$primary" -c postgres -- psql -U postgres -d postgres -Atc \
  "select client_addr, application_name, state, sync_state from pg_stat_replication;"
kubectl -n immich get pods -l cnpg.io/cluster=immich -o json \
  | jq -r '.items[] | [.metadata.name, .metadata.labels["istio.io/dataplane-mode"], (.metadata.annotations["ambient.istio.io/redirection"] // "missing")] | @tsv'
```

Expected: live Cluster `restartedAt` empty/absent; pod name/UID/creationTimestamp diff is empty (no pod recreated); Cluster healthy, readyInstances `2`; streaming replication active; both CNPG pods still ambient with `redirection=enabled`. If any pod was recreated or a flow broke, stop and investigate instead of proceeding.

- [x] **Step 5: Rollback instructions**

This is a no-op manifest cleanup; no traffic path changes. If a revert is required, restore the annotation line/comment (or revert the PR) and let ArgoCD sync; because the pods still carry the same annotation value, CNPG should not restart them. Do not add a new timestamp unless a controlled rolling restart is actually intended, and if one is added for a rollback, remove it after verification as documented in section 7 of the runbook.

**Completion gate:** PR merged; annotation absent from Git and live Cluster; pod UID/creationTimestamp diff empty; Cluster healthy/readyInstances 2; replication streaming; CNPG pods still captured; no unexpected changes.

---

### Task 3: Add the ambient capture alert

**Files:**
- Modify: `application.kube-prometheus.yaml` (kube-state-metrics label/annotation allowlists; remote-write drop for alert-only KSM metrics)
- Modify: `istio-alerts.yaml` (new `IstioPodNotCaptured` rule + comments)
- Modify: `.ci/test/prom-rules/istio-alerts.test.yaml` (promtool unit tests)

**Interfaces:**
- Consumes: kube-state-metrics v2.21.0 (`--metric-labels-allowlist`, `--metric-annotations-allowlist`); existing `istio-alerts` PrometheusRule in `monitoring` with `release: prom`; istio-cni's `ambient.istio.io/redirection: enabled` pod annotation; existing ambient pods use pod-level `istio.io/dataplane-mode: ambient` (no namespace labels yet).
- Produces: KSM series `kube_pod_labels{label_istio_io_dataplane_mode=...}`, `kube_namespace_labels{label_istio_io_dataplane_mode=...}`, and `kube_pod_annotations{annotation_ambient_istio_io_redirection=...}`; alert `IstioPodNotCaptured` (warning, `for: 5m`) that fires when a Running non-hostNetwork pod declares ambient intent by pod label or namespace label (minus pod label `none`) but lacks `annotation_ambient_istio_io_redirection="enabled"`; remote-write drop regex `kube_(pod_(annotations|labels)|namespace_labels)`; Task 5 documents the alert and live state. Intent uses the two label forms only; no explicit pod/namespace list is needed because every Phase 0 enrollment uses one of those labels. Accepted Phase 0 limitation: dropping the last ambient label also drops intent, so the alert cannot detect a chart upgrade that un-labels a pod; namespace labeling in later phases closes this for candidate namespaces, and Task 5 records the residual risk (a static selector branch for pod opt-in workloads such as `media` is deferred to a later phase).

- [x] **Step 1: Branch from latest `origin/main` and record the baseline**

```bash
git fetch origin
git worktree add .worktrees/istio-capture-alert -b feat/istio-capture-alert origin/main
cd .worktrees/istio-capture-alert
git branch --show-current
kubectl get pods -A -l istio.io/dataplane-mode=ambient -o json \
  | jq -r '.items[] | [.metadata.namespace, .metadata.name, .status.phase, (.spec.hostNetwork|tostring), (.metadata.annotations["ambient.istio.io/redirection"] // "missing")] | @tsv' | sort
kubectl get ns -l istio.io/dataplane-mode=ambient
kubectl -n monitoring get deploy prom-kube-state-metrics -o json | jq -r '.spec.template.spec.containers[0].image'
kubectl -n monitoring get deploy prom-kube-state-metrics -o json | jq -r '.spec.template.spec.containers[0].args[]'
```

Expected: at the plan-time HPA minimums, 35 ambient-labeled pods after Task 1 (34 Running, all with `redirection=enabled`, plus the completed Vikunja bootstrap hook pod missing the annotation); no namespace has `istio.io/dataplane-mode: ambient`; KSM image is `registry.k8s.io/kube-state-metrics/kube-state-metrics:v2.21.0`; KSM args currently contain no `--metric-labels-allowlist` or `--metric-annotations-allowlist`. Treat 35 as a dated observation, not a hard gate: query/router/store HPAs can add replicas (query 2–5, router 2–10, store 2–5), so a different count is expected after autoscaling; re-audit the actual live inventory and verify every ambient-labeled pod is captured against that inventory rather than failing on the number.

- [x] **Step 2: Configure bounded KSM label/annotation metrics and drop them from long-term storage**

In `application.kube-prometheus.yaml`, under `spec.source.helm.valuesObject["kube-state-metrics"]` (alongside `replicas`/`customResourceState`), add:

```yaml
          # Capture alert inputs only: bounded to the two ambient intent
          # labels and the istio-cni redirection annotation (see
          # istio-alerts.yaml). These metrics stay in local Prometheus for
          # alert evaluation; remote write drops them below.
          metricLabelsAllowlist:
            - pods=[istio.io/dataplane-mode]
            - namespaces=[istio.io/dataplane-mode]
          metricAnnotationsAllowList:
            - pods=[ambient.istio.io/redirection]
```

The chart values are lists joined into `--metric-labels-allowlist=pods=[istio.io/dataplane-mode],namespaces=[istio.io/dataplane-mode]` and `--metric-annotations-allowlist=pods=[ambient.istio.io/redirection]`; do not prefix the resource names with a leading `=` (that is a stale docs example and fails KSM's parser). In the same file, inside `remoteWrite[].writeRelabelConfigs` next to the other kube-state-metrics drops, add:

```yaml
                # Capture alert inputs (KSM pod/namespace labels and the
                # istio-cni redirection annotation) are evaluated on local
                # Prometheus; drop them from long-term storage like the other
                # alert-only KSM detail above.
                - action: drop
                  sourceLabels: [__name__]
                  regex: 'kube_(pod_(annotations|labels)|namespace_labels)'
```

Do not change any other kube-prometheus values or selectors.

- [x] **Step 3: Add the `IstioPodNotCaptured` rule to `istio-alerts.yaml`**

Update the file's top comment to document the capture alert and its intent sources, then append this rule at the end of the `istio` group's `rules` list:

```yaml
        # Capture alert: intent is declared only by a pod label or a
        # namespace label (with a pod-level `istio.io/dataplane-mode: none`
        # opt-out); pre-staged AuthorizationPolicies never declare intent.
        # `ambient.istio.io/redirection: enabled` is written by istio-cni only
        # on pods that were captured. KSM runs two replicas, so every input is
        # reduced with max by (namespace, pod, uid) before matching to avoid
        # many-to-many matches; hostNetwork and non-Running pods are ignored.
        # A chart change that drops the intent label is not visible here
        # (accepted Phase 0 limitation; see runbook section 6).
        - alert: IstioPodNotCaptured
          expr: >-
            max by (namespace, pod) (
              (
                (
                  max by (namespace, pod, uid) (kube_pod_status_phase{phase="Running"} == 1)
                  * on(namespace, pod, uid) group_left()
                    max by (namespace, pod, uid) (kube_pod_info{host_network="false"})
                  * on(namespace, pod, uid) group_left()
                    max by (namespace, pod, uid) (kube_pod_labels{label_istio_io_dataplane_mode="ambient"})
                )
                or
                (
                  max by (namespace, pod, uid) (kube_pod_status_phase{phase="Running"} == 1)
                  * on(namespace, pod, uid) group_left()
                    max by (namespace, pod, uid) (kube_pod_info{host_network="false"})
                  * on(namespace) group_left()
                    max by (namespace) (kube_namespace_labels{label_istio_io_dataplane_mode="ambient"})
                  unless on(namespace, pod, uid)
                    max by (namespace, pod, uid) (kube_pod_labels{label_istio_io_dataplane_mode="none"})
                )
              )
              unless on(namespace, pod, uid)
                max by (namespace, pod, uid) (kube_pod_annotations{annotation_ambient_istio_io_redirection="enabled"})
            )
          for: 5m
          labels:
            severity: warning
          annotations:
            summary: "Pod {{ $labels.namespace }}/{{ $labels.pod }} is not captured by the ambient mesh."
            description: >-
              Pod {{ $labels.namespace }}/{{ $labels.pod }} declares ambient
              intent through its pod or namespace label but lacks the
              ambient.istio.io/redirection=enabled annotation set by
              istio-cni, so it is outside ztunnel capture: traffic reaches it
              without a mesh identity and its outbound calls fail principal-only
              policies. Check the istio-cni pod logs on its node, recreate the
              pod after capture works, and see docs/istio-ambient-runbook.md.
```

- [x] **Step 4: Add promtool unit tests for the alert**

Append these test cases to the `tests:` list in `.ci/test/prom-rules/istio-alerts.test.yaml`:

```yaml
  - name: pod label intent without redirection fires once despite duplicate KSM scrapes
    interval: 1m
    input_series:
      - series: 'kube_pod_status_phase{namespace="app",pod="p1",uid="u1",phase="Running",instance="ksm-1"}'
        values: '1+0x200'
      - series: 'kube_pod_status_phase{namespace="app",pod="p1",uid="u1",phase="Running",instance="ksm-2"}'
        values: '1+0x200'
      - series: 'kube_pod_info{namespace="app",pod="p1",uid="u1",host_network="false",instance="ksm-1"}'
        values: '1+0x200'
      - series: 'kube_pod_info{namespace="app",pod="p1",uid="u1",host_network="false",instance="ksm-2"}'
        values: '1+0x200'
      - series: 'kube_pod_labels{namespace="app",pod="p1",uid="u1",label_istio_io_dataplane_mode="ambient",instance="ksm-1"}'
        values: '1+0x200'
      - series: 'kube_pod_labels{namespace="app",pod="p1",uid="u1",label_istio_io_dataplane_mode="ambient",instance="ksm-2"}'
        values: '1+0x200'
    alert_rule_test:
      - {eval_time: 1m, alertname: IstioPodNotCaptured, exp_alerts: []}
      - eval_time: 10m
        alertname: IstioPodNotCaptured
        exp_alerts:
          - exp_labels: {severity: warning, namespace: app, pod: p1}
            exp_annotations:
              summary: "Pod app/p1 is not captured by the ambient mesh."
              description: "Pod app/p1 declares ambient intent through its pod or namespace label but lacks the ambient.istio.io/redirection=enabled annotation set by istio-cni, so it is outside ztunnel capture: traffic reaches it without a mesh identity and its outbound calls fail principal-only policies. Check the istio-cni pod logs on its node, recreate the pod after capture works, and see docs/istio-ambient-runbook.md."

  - name: captured pod stays quiet
    interval: 1m
    input_series:
      - series: 'kube_pod_status_phase{namespace="app",pod="p1",uid="u1",phase="Running"}'
        values: '1+0x200'
      - series: 'kube_pod_info{namespace="app",pod="p1",uid="u1",host_network="false"}'
        values: '1+0x200'
      - series: 'kube_pod_labels{namespace="app",pod="p1",uid="u1",label_istio_io_dataplane_mode="ambient"}'
        values: '1+0x200'
      - series: 'kube_pod_annotations{namespace="app",pod="p1",uid="u1",annotation_ambient_istio_io_redirection="enabled"}'
        values: '1+0x200'
    alert_rule_test:
      - {eval_time: 10m, alertname: IstioPodNotCaptured, exp_alerts: []}

  - name: namespace label intent fires unless pod opts out
    interval: 1m
    input_series:
      - series: 'kube_namespace_labels{namespace="ns1",label_istio_io_dataplane_mode="ambient"}'
        values: '1+0x200'
      - series: 'kube_pod_status_phase{namespace="ns1",pod="p1",uid="u1",phase="Running"}'
        values: '1+0x200'
      - series: 'kube_pod_info{namespace="ns1",pod="p1",uid="u1",host_network="false"}'
        values: '1+0x200'
      - series: 'kube_pod_status_phase{namespace="ns1",pod="p2",uid="u2",phase="Running"}'
        values: '1+0x200'
      - series: 'kube_pod_info{namespace="ns1",pod="p2",uid="u2",host_network="false"}'
        values: '1+0x200'
      - series: 'kube_pod_labels{namespace="ns1",pod="p2",uid="u2",label_istio_io_dataplane_mode="none"}'
        values: '1+0x200'
    alert_rule_test:
      - eval_time: 10m
        alertname: IstioPodNotCaptured
        exp_alerts:
          - exp_labels: {severity: warning, namespace: ns1, pod: p1}
            exp_annotations:
              summary: "Pod ns1/p1 is not captured by the ambient mesh."
              description: "Pod ns1/p1 declares ambient intent through its pod or namespace label but lacks the ambient.istio.io/redirection=enabled annotation set by istio-cni, so it is outside ztunnel capture: traffic reaches it without a mesh identity and its outbound calls fail principal-only policies. Check the istio-cni pod logs on its node, recreate the pod after capture works, and see docs/istio-ambient-runbook.md."

  - name: hostNetwork and completed pods stay quiet
    interval: 1m
    input_series:
      - series: 'kube_pod_status_phase{namespace="app",pod="host",uid="u1",phase="Running"}'
        values: '1+0x200'
      - series: 'kube_pod_info{namespace="app",pod="host",uid="u1",host_network="true"}'
        values: '1+0x200'
      - series: 'kube_pod_labels{namespace="app",pod="host",uid="u1",label_istio_io_dataplane_mode="ambient"}'
        values: '1+0x200'
      - series: 'kube_pod_status_phase{namespace="app",pod="done",uid="u2",phase="Succeeded"}'
        values: '1+0x200'
      - series: 'kube_pod_status_phase{namespace="app",pod="done",uid="u2",phase="Running"}'
        values: '0+0x200'
      - series: 'kube_pod_info{namespace="app",pod="done",uid="u2",host_network="false"}'
        values: '1+0x200'
      - series: 'kube_pod_labels{namespace="app",pod="done",uid="u2",label_istio_io_dataplane_mode="ambient"}'
        values: '1+0x200'
    alert_rule_test:
      - {eval_time: 10m, alertname: IstioPodNotCaptured, exp_alerts: []}

  - name: namespace label intent with captured pod stays quiet
    interval: 1m
    input_series:
      - series: 'kube_namespace_labels{namespace="ns1",label_istio_io_dataplane_mode="ambient"}'
        values: '1+0x200'
      - series: 'kube_pod_status_phase{namespace="ns1",pod="p1",uid="u1",phase="Running"}'
        values: '1+0x200'
      - series: 'kube_pod_info{namespace="ns1",pod="p1",uid="u1",host_network="false"}'
        values: '1+0x200'
      - series: 'kube_pod_annotations{namespace="ns1",pod="p1",uid="u1",annotation_ambient_istio_io_redirection="enabled"}'
        values: '1+0x200'
    alert_rule_test:
      - {eval_time: 10m, alertname: IstioPodNotCaptured, exp_alerts: []}

  - name: pod and namespace labels both declare intent and fire once
    interval: 1m
    input_series:
      - series: 'kube_namespace_labels{namespace="ns1",label_istio_io_dataplane_mode="ambient"}'
        values: '1+0x200'
      - series: 'kube_pod_status_phase{namespace="ns1",pod="p1",uid="u1",phase="Running"}'
        values: '1+0x200'
      - series: 'kube_pod_info{namespace="ns1",pod="p1",uid="u1",host_network="false"}'
        values: '1+0x200'
      - series: 'kube_pod_labels{namespace="ns1",pod="p1",uid="u1",label_istio_io_dataplane_mode="ambient"}'
        values: '1+0x200'
    alert_rule_test:
      - eval_time: 10m
        alertname: IstioPodNotCaptured
        exp_alerts:
          - exp_labels: {severity: warning, namespace: ns1, pod: p1}
            exp_annotations:
              summary: "Pod ns1/p1 is not captured by the ambient mesh."
              description: "Pod ns1/p1 declares ambient intent through its pod or namespace label but lacks the ambient.istio.io/redirection=enabled annotation set by istio-cni, so it is outside ztunnel capture: traffic reaches it without a mesh identity and its outbound calls fail principal-only policies. Check the istio-cni pod logs on its node, recreate the pod after capture works, and see docs/istio-ambient-runbook.md."

  - name: pending ambient pod stays quiet
    interval: 1m
    input_series:
      - series: 'kube_pod_status_phase{namespace="app",pod="pending",uid="u3",phase="Pending"}'
        values: '1+0x200'
      - series: 'kube_pod_status_phase{namespace="app",pod="pending",uid="u3",phase="Running"}'
        values: '0+0x200'
      - series: 'kube_pod_info{namespace="app",pod="pending",uid="u3",host_network="false"}'
        values: '1+0x200'
      - series: 'kube_pod_labels{namespace="app",pod="pending",uid="u3",label_istio_io_dataplane_mode="ambient"}'
        values: '1+0x200'
    alert_rule_test:
      - {eval_time: 10m, alertname: IstioPodNotCaptured, exp_alerts: []}

  - name: recreated pod with same name and new uid fires for the new pod
    interval: 1m
    input_series:
      - series: 'kube_pod_status_phase{namespace="app",pod="p1",uid="u-old",phase="Succeeded"}'
        values: '1+0x200'
      - series: 'kube_pod_info{namespace="app",pod="p1",uid="u-old",host_network="false"}'
        values: '1+0x200'
      - series: 'kube_pod_labels{namespace="app",pod="p1",uid="u-old",label_istio_io_dataplane_mode="ambient"}'
        values: '1+0x200'
      - series: 'kube_pod_annotations{namespace="app",pod="p1",uid="u-old",annotation_ambient_istio_io_redirection="enabled"}'
        values: '1+0x200'
      - series: 'kube_pod_status_phase{namespace="app",pod="p1",uid="u-new",phase="Running"}'
        values: '1+0x200'
      - series: 'kube_pod_info{namespace="app",pod="p1",uid="u-new",host_network="false"}'
        values: '1+0x200'
      - series: 'kube_pod_labels{namespace="app",pod="p1",uid="u-new",label_istio_io_dataplane_mode="ambient"}'
        values: '1+0x200'
    alert_rule_test:
      - eval_time: 10m
        alertname: IstioPodNotCaptured
        exp_alerts:
          - exp_labels: {severity: warning, namespace: app, pod: p1}
            exp_annotations:
              summary: "Pod app/p1 is not captured by the ambient mesh."
              description: "Pod app/p1 declares ambient intent through its pod or namespace label but lacks the ambient.istio.io/redirection=enabled annotation set by istio-cni, so it is outside ztunnel capture: traffic reaches it without a mesh identity and its outbound calls fail principal-only policies. Check the istio-cni pod logs on its node, recreate the pod after capture works, and see docs/istio-ambient-runbook.md."

  - name: policy pre-staged without label intent stays quiet
    interval: 1m
    input_series:
      - series: 'kube_pod_status_phase{namespace="app",pod="p9",uid="u9",phase="Running"}'
        values: '1+0x200'
      - series: 'kube_pod_info{namespace="app",pod="p9",uid="u9",host_network="false"}'
        values: '1+0x200'
    alert_rule_test:
      - {eval_time: 10m, alertname: IstioPodNotCaptured, exp_alerts: []}
```

- [x] **Step 5: Assert, validate, commit, and open the PR**

```bash
set -euo pipefail
git add application.kube-prometheus.yaml istio-alerts.yaml .ci/test/prom-rules/istio-alerts.test.yaml
git diff --cached --check
yq '.spec.source.helm.valuesObject["kube-state-metrics"].metricLabelsAllowlist | join(",")' application.kube-prometheus.yaml
yq '.spec.source.helm.valuesObject["kube-state-metrics"].metricAnnotationsAllowList | join(",")' application.kube-prometheus.yaml
yq -e '.spec.source.helm.valuesObject.prometheus.prometheusSpec.remoteWrite[0].writeRelabelConfigs[] | select(.action=="drop" and .sourceLabels==["__name__"] and .regex=="kube_(pod_(annotations|labels)|namespace_labels)")' application.kube-prometheus.yaml >/dev/null
test "$(yq ea 'select(.kind=="PrometheusRule" and .metadata.name=="istio-alerts") | [.spec.groups[].rules[] | select(.alert=="IstioPodNotCaptured")] | length' istio-alerts.yaml)" = 1
sh .ci/validate-prom-rules.sh
sh .ci/validate.sh
sh .ci/validate-pluto.sh
sh .ci/validate-helm.sh
git commit -m "feat(istio): alert when an intended pod is not mesh-captured"
git push -u origin feat/istio-capture-alert
gh pr create --base main --head feat/istio-capture-alert \
  --title "feat(istio): alert when an intended pod is not mesh-captured" \
  --body "Adds IstioPodNotCaptured to istio-alerts.yaml with promtool unit tests. Intent is declared only by pod/namespace istio.io/dataplane-mode labels (pod none opts out); captured state is the istio-cni ambient.istio.io/redirection=enabled annotation. Enables bounded kube-state-metrics labels/annotations allowlists in kube-prometheus values and drops those alert-only metrics from remote write. KSM replica duplicates are aggregated; hostNetwork and completed pods are ignored. Spec: docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-design.md"
```

Expected: `metricLabelsAllowlist` joins to `pods=[istio.io/dataplane-mode],namespaces=[istio.io/dataplane-mode]`; `metricAnnotationsAllowList` joins to `pods=[ambient.istio.io/redirection]`; the `yq -e` remote-write drop assertion exits 0; exactly 1 `IstioPodNotCaptured` rule; `validate-prom-rules.sh` passes `promtool check rules` and all unit tests; validate/pluto pass; Helm validates or the documented local immich-only known failure is recorded (then use `SKIP=helm-validate git commit ...`).

- [x] **Step 6: Post-merge live verification**

Wait for ArgoCD apps `kube-prometheus` and root to Sync; KSM Deployment rolls out with new args and the PrometheusRule is applied. Verify:

```bash
set -euo pipefail
kubectl -n monitoring get deploy prom-kube-state-metrics -o json | jq -r '.spec.template.spec.containers[0].args[]'
kubectl -n monitoring rollout status deploy/prom-kube-state-metrics --timeout=5m
kubectl -n monitoring get prometheusrule istio-alerts -o json \
  | jq -r '.spec.groups[].rules[] | select(.alert=="IstioPodNotCaptured") | .expr'
kubectl get pods -A -o json \
  | jq -r '.items[] | select(.metadata.labels["istio.io/dataplane-mode"]=="ambient") | [.metadata.namespace,.metadata.name,.metadata.uid] | @tsv' | sort > /tmp/live-ambient-pods.tsv
kubectl get pods -A -o json \
  | jq -r '.items[] | select(.status.phase=="Running" and (.spec.hostNetwork|not) and (.metadata.labels["istio.io/dataplane-mode"]=="ambient")) | [.metadata.namespace,.metadata.name,.metadata.uid] | @tsv' | sort > /tmp/live-intended-pods.tsv
test "$(kubectl -n monitoring get pods -l app.kubernetes.io/instance=prom-kp-prometheus -o json | jq '.items | length')" -eq 2
trap 'kill "${PROMF:-}" 2>/dev/null || true' EXIT
INTENT='max by (namespace, pod, uid) ((
  max by (namespace, pod, uid) (kube_pod_status_phase{phase="Running"} == 1)
  * on(namespace, pod, uid) group_left()
    max by (namespace, pod, uid) (kube_pod_info{host_network="false"})
  * on(namespace, pod, uid) group_left()
    max by (namespace, pod, uid) (kube_pod_labels{label_istio_io_dataplane_mode="ambient"})
) or (
  max by (namespace, pod, uid) (kube_pod_status_phase{phase="Running"} == 1)
  * on(namespace, pod, uid) group_left()
    max by (namespace, pod, uid) (kube_pod_info{host_network="false"})
  * on(namespace) group_left()
    max by (namespace) (kube_namespace_labels{label_istio_io_dataplane_mode="ambient"})
  unless on(namespace, pod, uid)
    max by (namespace, pod, uid) (kube_pod_labels{label_istio_io_dataplane_mode="none"})
))'
for p in $(kubectl -n monitoring get pods -l app.kubernetes.io/instance=prom-kp-prometheus -o jsonpath='{.items[*].metadata.name}'); do
  kubectl -n monitoring port-forward "pod/$p" 19090:9090 >/tmp/prom-pf.log 2>&1 &
  PROMF=$!
  sleep 1
  echo "=== $p"
  curl -fsSG 'http://127.0.0.1:19090/api/v1/rules' \
    | jq -r '.data.groups[] | select(.name=="istio") | .rules[] | select(.name=="IstioPodNotCaptured") | [.name,.state,.health] | @tsv'
  curl -fsSG 'http://127.0.0.1:19090/api/v1/query' \
    --data-urlencode 'query=max by (namespace, pod, uid) (kube_pod_labels{label_istio_io_dataplane_mode="ambient"})' \
    | jq -r '.data.result[] | [.metric.namespace,.metric.pod,.metric.uid] | @tsv' | sort > "/tmp/ksm-labels-$p.tsv"
  diff -u /tmp/live-ambient-pods.tsv "/tmp/ksm-labels-$p.tsv"
  curl -fsSG 'http://127.0.0.1:19090/api/v1/query' \
    --data-urlencode "query=$INTENT" \
    | jq -r '.data.result[] | [.metric.namespace,.metric.pod,.metric.uid] | @tsv' | sort > "/tmp/intent-pods-$p.tsv"
  diff -u /tmp/live-intended-pods.tsv "/tmp/intent-pods-$p.tsv"
  curl -fsSG 'http://127.0.0.1:19090/api/v1/query' \
    --data-urlencode 'query=count(count by (namespace, pod, uid) (kube_pod_annotations{annotation_ambient_istio_io_redirection="enabled"}))' \
    | jq -r '.data.result[].value[1]'
  curl -fsSG 'http://127.0.0.1:19090/api/v1/query' \
    --data-urlencode 'query=count(kube_namespace_labels)' \
    | jq -r '.data.result[].value[1]'
  curl -fsSG 'http://127.0.0.1:19090/api/v1/query' \
    --data-urlencode 'query=count(kube_namespace_labels{label_istio_io_dataplane_mode=~".+"})' \
    | jq -r '.data.result[].value[1] // "0"'
  curl -fsSG 'http://127.0.0.1:19090/api/v1/query' --data-urlencode 'query=ALERTS{alertname="IstioPodNotCaptured"}' \
    | jq '.data.result | length'
  kill "$PROMF"
  wait "$PROMF" 2>/dev/null || true
done
trap - EXIT
```

Expected: KSM args include `--metric-labels-allowlist=pods=[istio.io/dataplane-mode],namespaces=[istio.io/dataplane-mode]` and `--metric-annotations-allowlist=pods=[ambient.istio.io/redirection]`; both KSM replicas Ready; **both** local Prometheus replicas (`prometheus-prom-kp-prometheus-0` and `prometheus-prom-kp-prometheus-1`) independently report the rule present with health ok and state inactive (or pending/firing only if a real uncaptured pod exists), `ALERTS` empty (`0`), and no unexpected scrape errors. On each replica, the deduplicated `kube_pod_labels` UID set equals `/tmp/live-ambient-pods.tsv`, and the complete intent-expression UID set equals `/tmp/live-intended-pods.tsv` (both `diff -u` commands exit 0); this proves the full Running/hostNetwork/UID joins have live inputs rather than merely checking counts independently. The deduplicated annotation-enabled count equals the live Running captured ambient pod count; raw un-deduplicated counts would be doubled because KSM has two replicas, so always count with `count by (namespace, pod, uid)`. `count(kube_namespace_labels)` is greater than 0 (KSM v2.21.0 emits one `kube_namespace_labels` series per namespace once the allowlist is non-empty, even when the label is absent, verified in its `createPrometheusLabelKeysValues` source; if 0, inspect raw KSM scrape/args before concluding the source is blind or misconfigured), and `count(kube_namespace_labels{label_istio_io_dataplane_mode=~".+"})` is 0 because Phase 0 labels no namespaces (the namespace-label branch itself is covered by the promtool tests and gains live inputs in Phase 2/3). Treat 35/34 as dated plan-time HPA-minimum observations: if query/router/store HPAs added replicas, the set comparisons and counts must match the actual live inventory, not fixed numbers. If an alert fires, inspect the named pod and istio-cni logs; do not delete the rule to silence it. Confirm the remote-write drop in the manifest (`yq -e` assertion in Step 5) and no unexpected Prometheus scrape errors exist.

- [x] **Step 7: Rollback instructions**

Revert the PR (alert rule, KSM allowlists, remote-write drop) and let ArgoCD sync; the alert stops evaluating and KSM stops emitting the extra labels/annotations metrics. No workload traffic or policy changes. Removing the alert and the metric source together is safe because the alert is not referenced by any traffic policy.

**Completion gate:** PR merged; KSM emits the bounded label/annotation metrics; `IstioPodNotCaptured` is healthy and inactive on the live fleet; unit tests cover duplicate KSM series, pod-label intent, captured quiet, namespace intent + `none` opt-out, namespace intent with captured pod quiet, both pod+namespace labels firing once, Pending and hostNetwork/Succeeded/opted-out quiet, recreated pod with a new uid, and policy-only quiet; no unexpected alert firing or scrape errors.

---

### Task 4: Register new nodes with the ambient not-ready taint

**Files:**
- Modify: `/home/nick/Documents/workspace/infra/k8s/k8s-setup-user-data.sh` (separate git repository at `~/Documents/workspace/infra/k8s`, no remote; commit locally only)
- Modify: `/home/nick/Documents/workspace/infra/k8s/docs/outstanding.md` (note the fresh-bootstrap exception; same local repo)

**Interfaces:**
- Consumes: existing `/etc/default/kubelet` `KUBELET_EXTRA_ARGS` write in `k8s-setup-user-data.sh` (used by both `10-kube-node.sh` and `11-kube-control-plane.sh`); `BOOTSTRAP_NODE` (hostname ending `01`) which runs `kubeadm init`; istiod's already-enabled node untaint controller (`PILOT_ENABLE_NODE_UNTAINT_CONTROLLERS=true`, taint `cni.istio.io/not-ready`, RBAC `patch` on nodes).
- Produces: future non-bootstrap nodes provisioned from the user-data file register with taint `cni.istio.io/not-ready:NoSchedule`; istiod removes it once istio-cni and ztunnel are Ready on the node. The bootstrap node (`BOOTSTRAP_NODE=true`, a fresh `kubeadm init`) is deliberately excluded so istiod/CoreDNS/ArgoCD can schedule before any istiod exists to untaint it. On a from-scratch cluster, tainted workers also cannot schedule ArgoCD or istiod before istiod exists, so a fresh-cluster rebuild requires the documented bootstrap path (provision initial workers without the taint, or install ArgoCD/istiod independently) until the bootstrap rewrite adds a flag; this task verifies joining the existing cluster only and records the fresh-cluster prerequisite in `docs/outstanding.md`. Existing nodes are untouched. Task 5 records the setting in the runbook; a real new-node join test remains Phase 4.

- [x] **Step 1: Verify the external repo baseline and istiod untaint controller**

```bash
git -C /home/nick/Documents/workspace/infra/k8s status --short
git -C /home/nick/Documents/workspace/infra/k8s log --oneline -3
kubectl -n istio-system get deploy istiod -o json \
  | jq -r '.spec.template.spec.containers[0].env[] | select(.name|test("PILOT_ENABLE_NODE_UNTAINT_CONTROLLERS|PILOT_NODE_UNTAINT_CONTROLLERS_TAINT_NAME")) | [.name,.value] | @tsv'
kubectl -n istio-system get clusterrole istiod-clusterrole-istio-system -o json \
  | jq -r '.rules[] | select(.resources|index("nodes")) | .verbs | join(",")'
kubectl get nodes -o json \
  | jq -r '.items[] | [.metadata.name, ([.spec.taints[]? | .key+"="+(.value//"")+":"+.effect] | join(","))] | @tsv'
kubectl version -o json | jq -r '.serverVersion.gitVersion'
kubectl -n istio-system get ds ztunnel istio-cni-node -o json \
  | jq -r '.items[] | [.metadata.name, ([.spec.template.spec.tolerations[]? | ((.key // "*")+":"+(.effect // "*")+":"+(.operator // ""))] | join(","))] | @tsv'
kubectl taint nodes vmubtkube-a01 'cni.istio.io/not-ready:NoSchedule' --dry-run=client -o json \
  | jq -r '.spec.taints[] | select(.key=="cni.istio.io/not-ready") | [.key, (.value // ""), .effect] | @tsv'
```

Expected: `~/Documents/workspace/infra/k8s` is clean; istiod env has `PILOT_ENABLE_NODE_UNTAINT_CONTROLLERS=true` and `PILOT_NODE_UNTAINT_CONTROLLERS_TAINT_NAME=cni.istio.io/not-ready`; the clusterrole grants `patch` on `nodes`; no existing node carries `cni.istio.io/not-ready` (the change affects only future non-bootstrap nodes). The DaemonSets `ztunnel` and `istio-cni-node` each tolerate all `NoSchedule` taints (an `effect: NoSchedule, operator: Exists` entry, rendered here as `*:NoSchedule:Exists` or similar), so they can schedule on a tainted new node and become Ready before the controller untaints it; if either lacks that toleration, stop and report—new nodes would stay tainted forever. Server version is Kubernetes 1.37.x; kubelet v1.37.3 still exposes `--register-with-taints` and its `RegisterWithTaintsVar` uses `ParseTaints`, which accepts the canonical empty-value `key:effect` form (the dry-run parse shows `cni.istio.io/not-ready`, empty value, `NoSchedule`). If the live kubelet version differs, verify `kubelet --help | grep register-with-taints` on a node and the parse output before rollout; istiod's untaint controller matches by taint key. If the controller is not enabled/RBAC missing, stop and report (it is part of the design's precondition).

- [x] **Step 2: Add the registration taint flag to the shared kubelet extra args**

In `k8s-setup-user-data.sh`, replace the existing node-IP comment/line with an updated comment and a `BOOTSTRAP_NODE`-conditional `KUBELET_EXTRA_ARGS` value:

```bash
# Pin the kubelet's node IP. Left to auto-detection, a control plane can pick
# up the keepalived VIP, and every address change makes kubelet request a new
# serving certificate (a02 piled up 3,000+ of them). kubeadm's kubelet drop-in
# reads KUBELET_EXTRA_ARGS from this file whichever way the node joins.
# Non-bootstrap nodes also register with the Istio ambient not-ready taint so
# workloads cannot schedule before istio-cni and ztunnel are Ready; istiod's
# untaint controller removes it once both are Ready. The bootstrap node runs
# kubeadm init before any istiod exists, so it must stay untainted (otherwise
# istiod, CoreDNS and ArgoCD cannot schedule and a fresh cluster deadlocks).
# This runs at first boot only and affects only nodes provisioned after the
# change.
if [ "$BOOTSTRAP_NODE" = true ]; then
  KUBELET_EXTRA_ARGS="--node-ip=${MY_IP4}"
else
  KUBELET_EXTRA_ARGS="--node-ip=${MY_IP4} --register-with-taints=cni.istio.io/not-ready:NoSchedule"
fi
echo "KUBELET_EXTRA_ARGS=${KUBELET_EXTRA_ARGS}" | tee /etc/default/kubelet
```

Do not change any other provisioning line, node IP logic, kubeadm config, or live node objects. The kubelet flag syntax is canonical empty-value `key:effect` (`cni.istio.io/not-ready:NoSchedule`), not the `key=:effect` spelling; both parse to key `cni.istio.io/not-ready`, empty value, effect `NoSchedule`, but use the canonical form in the script. Kubeadm applies the control-plane role taint separately; do not add a control-plane taint to the shared line. The bootstrap node is identified by the existing `BOOTSTRAP_NODE` test (`hostname` ending `01`); do not change that detection.

In the same repo, append this note under the "Cluster bootstrap and join" list in `docs/outstanding.md` (after item 7):

```markdown
Note: a fresh `kubeadm init` bootstrap node must not register with the
Istio ambient `cni.istio.io/not-ready:NoSchedule` taint. `k8s-setup-user-data.sh`
adds `--register-with-taints=...` only when `BOOTSTRAP_NODE` is false, because
on a fresh cluster no istiod exists yet to remove the taint and schedule pods.
On a from-scratch cluster, tainted workers also cannot schedule ArgoCD or
istiod before istiod exists, so the fresh-cluster bootstrap path must either
provision the initial worker(s) without the taint or install ArgoCD/istiod
independently until istiod is running. The current user-data has no flag for
that; add one in the bootstrap rewrite (item 5) and verify on a throwaway
cluster before relying on the taint for a fresh build.
```

- [x] **Step 3: Validate and commit in the external local repo**

```bash
bash -n /home/nick/Documents/workspace/infra/k8s/k8s-setup-user-data.sh
grep -nF 'if [ "$BOOTSTRAP_NODE" = true ]; then' /home/nick/Documents/workspace/infra/k8s/k8s-setup-user-data.sh
grep -nF 'KUBELET_EXTRA_ARGS="--node-ip=${MY_IP4}"' /home/nick/Documents/workspace/infra/k8s/k8s-setup-user-data.sh
grep -nF 'KUBELET_EXTRA_ARGS="--node-ip=${MY_IP4} --register-with-taints=cni.istio.io/not-ready:NoSchedule"' /home/nick/Documents/workspace/infra/k8s/k8s-setup-user-data.sh
git -C /home/nick/Documents/workspace/infra/k8s diff --check
git -C /home/nick/Documents/workspace/infra/k8s add k8s-setup-user-data.sh docs/outstanding.md
git -C /home/nick/Documents/workspace/infra/k8s diff --cached --check
git -C /home/nick/Documents/workspace/infra/k8s commit -m "Register new nodes with Istio ambient not-ready taint"
git -C /home/nick/Documents/workspace/infra/k8s log --oneline -1
```

Expected: `bash -n` exits 0; the `BOOTSTRAP_NODE` test and both `KUBELET_EXTRA_ARGS` assignments match exactly once (the bootstrap branch has no taint flag; the non-bootstrap branch has the exact taint flag); diff whitespace clean; local commit created containing both files; note the fresh-bootstrap caveat in `docs/outstanding.md`. No remote exists, so do not push or open a PR; record the commit hash for the Task 5 runbook/PR.

- [x] **Step 4: Verify existing nodes are unchanged and document the deferred join check**

```bash
kubectl get nodes -o json \
  | jq -r '.items[] | [.metadata.name, ([.spec.taints[]? | .key+"="+(.value//"")+":"+.effect] | join(","))] | @tsv'
```

Expected: identical node taints to Step 1 (no `cni.istio.io/not-ready` on existing nodes). Do not taint existing nodes and do not reboot/join a node in this task; Phase 4 of the design verifies a new node joining with the taint and losing it once ztunnel runs. A fresh rebuild of the bootstrap node (hostname ending `01`) deliberately stays untainted because it has no istiod to remove the taint during `kubeadm init`.

- [x] **Step 5: Rollback instructions**

Revert the local commit or remove the `--register-with-taints=...` flag and bootstrap condition (restore the original line/comment and remove the `docs/outstanding.md` note). This affects only future node provisioning; no live node or workload changes. If a node was already created with the taint and the controller is disabled before join, remove the taint manually only as an explicit recovery step; do not change existing nodes for this task's rollback.

**Completion gate:** external local commit contains the exact flag only in the non-bootstrap branch, the bootstrap branch has no taint flag, and `docs/outstanding.md` notes both the fresh-bootstrap exception and the fresh-cluster worker scheduling prerequisite; `bash -n` passes; istiod untaint controller env/RBAC verified; existing node taints unchanged; commit hash recorded for Task 5.

---

### Task 5: Record the Phase 0 audit and reconcile the ambient runbook

**Files:**
- Modify: `docs/istio-ambient-runbook.md`
- Modify: `TODO.md` (policy-coverage backlog wording only)
- Modify: `application.istiod.yaml` (comment-only refresh of the stale node-untaint-controller comment; no values change)

**Interfaces:**
- Consumes: verified live state after Tasks 1–4; Thanos plan Task 6 audit procedure (`docs/superpowers/plans/2026-12-21-istio-thanos.md` Task 6 Steps 1–2); CNPG and Immich cleanup state; new capture alert/KSM metrics; external kubelet commit.
- Produces: `docs/istio-ambient-runbook.md` sections 1–4 and 6 aligned with live state and the design rules, new section 8 documenting the Thanos enrollment/audit, updated namespace/pod enrollment wording (and matching TODO bullet), and an updated `application.istiod.yaml` comment; no functional manifest changes.

- [x] **Step 1: Branch from latest `origin/main` and run the read-only live audit**

```bash
git fetch origin
git worktree add .worktrees/istio-rollout-phase-0-runbook -b docs/istio-rollout-phase-0-runbook origin/main
cd .worktrees/istio-rollout-phase-0-runbook
git branch --show-current
kubectl get pods -A -l istio.io/dataplane-mode=ambient -o wide --show-labels
kubectl get ns -l istio.io/dataplane-mode=ambient
kubectl get authorizationpolicy -A -o json \
  | jq -r '.items[] | [.metadata.namespace, .metadata.name, ([.status.conditions[]? | .type+"="+.status] | join(","))] | @tsv' | sort
kubectl get networkpolicy -A -o name | sort
kubectl get pods -A -o json \
  | jq -r '.items[] | select(.metadata.labels["istio.io/dataplane-mode"]=="ambient") | [.metadata.namespace,.metadata.name,.status.phase,(.spec.hostNetwork|tostring),(.metadata.annotations["ambient.istio.io/redirection"]//"missing")] | @tsv' | sort
ZT=$(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
kubectl -n istio-system port-forward "pod/$ZT" 15000:15000 >/tmp/ztunnel-portforward.log 2>&1 &
ZTPF=$!
sleep 1
curl -fsS http://127.0.0.1:15000/config_dump \
  | jq -r '.workloads[] | select(.namespace=="thanos") | [.name, .serviceAccount, .protocol] | @tsv'
kill "$ZTPF"
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=30m --tail=500 \
  | grep -E 'src[.]identity="spiffe://cluster[.]local/ns/thanos/sa/|dst[.]identity="spiffe://cluster[.]local/ns/thanos/sa/|allow policies exist, but none allowed' | tail -150
kubectl -n istio-system top pods -l app=ztunnel
kubectl -n monitoring get prometheusrule istio-alerts -o json \
  | jq -r '.spec.groups[].rules[] | select(.alert=="IstioPodNotCaptured") | [.alert,.labels.severity,.for] | @tsv'
kubectl -n monitoring port-forward svc/prom-kp-prometheus 19090:9090 >/tmp/prom-pf.log 2>&1 &
PROMF=$!
sleep 1
curl -fsSG 'http://127.0.0.1:19090/api/v1/query' --data-urlencode 'query=count(up{pod=~"(caching-bucket-memcached|index-cache-memcached).*"} == 1)' | jq -r '.status, (.data.result[0].value[1] // "missing")'
curl -fsSG 'http://127.0.0.1:19090/api/v1/query' --data-urlencode 'query=count(up{pod=~"(caching-bucket-memcached|index-cache-memcached).*"})' | jq -r '.status, (.data.result[0].value[1] // "missing")'
curl -fsSG 'http://127.0.0.1:19090/api/v1/query' --data-urlencode 'query=ALERTS{alertname="IstioPodNotCaptured"}' | jq '.data.result | length'
kill "$PROMF"
Q=$(kubectl -n thanos get svc thanos-query -o jsonpath='{.spec.clusterIP}')
curl -fsSG "http://${Q}:9090/api/v1/query" --data-urlencode 'query=up{cluster="vmubtkube-a"}' | jq -r '.status, (.data.result|length)'
curl -fsSG "http://${Q}:9090/api/v1/query" --data-urlencode 'query=up{cluster="ext"}' | jq -r '.status, (.data.result|length)'
curl -fsSG "http://${Q}:9090/api/v1/query" --data-urlencode 'query=up{cluster="docker01"}' | jq -r '.status, (.data.result|length)'
```

Also perform the remaining read-only checks from `docs/superpowers/plans/2026-12-21-istio-thanos.md` Task 6 Step 1 (all Thanos pods/identities/automount, NetworkPolicy shapes, ztunnel config dump/log identities, Prometheus/Thanos tenant freshness, connection evidence; never print certificates), repeat the Task 3 Step 6 per-replica checks against `prometheus-prom-kp-prometheus-0` and `prometheus-prom-kp-prometheus-1` (rule health/inactive, KSM label UID set vs live, complete intent expression vs live, `kube_namespace_labels` count, `ALERTS` length), and verify `kubectl -n default get cluster default -o jsonpath='{.metadata.annotations.kubectl\.kubernetes\.io/restartedAt}'` and the Immich equivalent are empty. Repeat the cache/tenant health checks from Task 1 Step 4: both memcached `up == 1` targets, all three tenant timestamps fresher than 600 seconds with no warnings/partial responses, a 24-hour historical query returns data, and every store pod reports nonzero/increasing bucket and index cache hits with no cache errors. Expected after Tasks 1–4: plan-time HPA-minimum 35 ambient-labeled pods (34 Running with `redirection=enabled`, plus the completed Vikunja bootstrap hook; record actual live counts and verify the full UID set rather than treating 35 as invariant if HPAs scaled), no namespace labels, 21 AuthorizationPolicies all `ZtunnelAccepted=True`, both memcached pods HBONE with SA names above, `IstioPodNotCaptured` present and inactive (`ALERTS` length 0) on both Prometheus replicas, both memcached scrape targets `up == 1`, all three tenant query results non-empty and fresh with no warnings, ztunnel CPU normal; no unexpected callers or denials. If any unexpected caller, denial, uncaptured Running pod, or alert firing appears, stop and report before editing docs.

- [x] **Step 2: Update runbook sections 1–4 and 6, and add the Thanos section**

Edit `docs/istio-ambient-runbook.md` using the audit output:

- **Intro / Section 1 (enrolled workloads and identities):** change the opening line's "Thanos stack (in progress)" to completed and reference section 8. In section 1, replace the stale 28-pod/27-Running state with the post-Phase-0 live state: record the actual live ambient-labeled count and per-workload replica counts, noting that 35 ambient-labeled pods (34 Running + completed Vikunja bootstrap hook) was the plan-time HPA-minimum observation and query/router/store HPAs can raise it; no namespaces labeled yet. Update the `thanos` bullet to the live pod counts (at minimum: query 2, receive-router 2, store 2, compact 1, receive-controller 1, receive-ingestors 5, memcached 2 = 15); remove receive-ingestors/memcached from the "Not enrolled" list. Record that every Running ambient pod carries `ambient.istio.io/redirection=enabled` and that Phase 0 remains pod-level with no namespace labels (namespace switches start in the design's later phases). Reword "Enrollment is pod-level only / No namespace is enrolled" as the current Phase 0 state, not as a rule that contradicts the design's namespace-label rule 6.
- **Section 2 (policies and rollout order):** update the AuthorizationPolicies heading/live count (21, all `ZtunnelAccepted=True`), remove the "receive-ingestor and both memcached policies are pre-staged and inert while those pods remain unmeshed" sentence, and state all 21 policies are active on their enrolled selectors. Keep the live NetworkPolicy list aligned with the audit (CNPG transitional, Immich/WeKnora boundary/transitional, seven Thanos transitional policies still narrowing unmeshed Prometheus scrape `ipBlock` callers; no `thanos-query` NetworkPolicy; Vikunja/authz none).
- **Section 3 (traffic matrix and audit result):** add the Thanos observed rows and conclusion from the Task 6 audit — query→store/ingestors `10901`, router→ingestors `10901`, store→both memcached `11211` HBONE, Grafana/LAN query `9090`, Prometheus metric scrapes to the transitional ipBlock ports, remote-write clients including external `docker01` SNAT inside `192.168.224.0/20`, S3/OTel/controller API egress, no ingestor peer traffic, no query/router inbound gRPC, and the port-forward TSDB diagnostic result; note no additional AuthorizationPolicy needed. Add the Phase 0 audit conclusion (capture alert inactive, Immich/CNPG annotation cleanup complete, kubelet taint setting recorded). Reference section 8 for Thanos details.
- **Section 4 (validation commands):** update expected ambient pod count to the recorded live count (35 at plan-time HPA minimums) and policy count to 21 (all accepted), add the `redirection=enabled` annotation check, the `IstioPodNotCaptured`/KSM queries, and point to section 8 for Thanos validation. Use deduplicated KSM counts (`count(count by (namespace, pod, uid) (kube_pod_labels{...}))` and the matching annotation query) and verify the full UID set against live pods; raw counts are doubled because kube-state-metrics has two replicas, and HPA replica changes must not be treated as failures. Remove the stale "28 at the 2026-12-22 audit" text.
- **Section 6 (operational notes):** add bullets for:
  - `IstioPodNotCaptured`: intent only from pod or namespace `istio.io/dataplane-mode: ambient` labels (pod `istio.io/dataplane-mode: none` opts out; never inferred from policies); capture signal is `ambient.istio.io/redirection=enabled` from istio-cni; hostNetwork and completed pods ignored; KSM label/annotation allowlists supply `kube_pod_labels`, `kube_namespace_labels`, `kube_pod_annotations`, are reduced across KSM replicas, and are dropped from remote write (they are queryable only on local Prometheus `prometheus_vmubtkube-a`, not through Thanos); `ENABLE_AMBIENT_DETECTION_RETRY=false` means a failed creation check leaves a pod uncaptured; response is to check istio-cni logs on the node and recreate the pod, not delete the alert. Record the accepted Phase 0 limitations: a chart upgrade that drops a pod's last ambient label also drops declared intent so this alert cannot see it (namespace labeling in design Phases 2–3 closes this for candidate namespaces; a static selector list for pod opt-in workloads such as `media` is deferred to a later phase), if an unplanned reboot loses in-pod capture rules while the `redirection=enabled` annotation remains (runbook rule 7), the annotation-based alert cannot detect it either, and the annotation signal is verified on every Running ambient pod including `bypass-inbound-capture` pods (Envoy and `weknora-frontend`)—if a future Istio upgrade stops annotating bypass pods, the alert needs another capture signal.
  - New-node taint: future non-bootstrap nodes register with `--register-with-taints=cni.istio.io/not-ready:NoSchedule` (canonical empty-value `key:effect` form) via `KUBELET_EXTRA_ARGS` in `~/Documents/workspace/infra/k8s/k8s-setup-user-data.sh` (record the local repo commit hash in the PR); the bootstrap node (hostname ending `01`, fresh `kubeadm init`) is deliberately excluded so istiod/CoreDNS/ArgoCD can schedule before any istiod exists to untaint it; istiod's untaint controller removes the taint on joining nodes once istio-cni and ztunnel are Ready, which depends on `ztunnel` and `istio-cni-node` tolerating all `NoSchedule` taints (verify in Task 4; a chart upgrade dropping that toleration would leave new nodes tainted forever); existing nodes are unchanged; a fresh-cluster rebuild with tainted workers also requires the bootstrap path recorded in `docs/outstanding.md` (initial workers untainted, or ArgoCD/istiod installed independently until istiod runs); the new-node join check is deferred to the design's Phase 4.
- **Policy selection guidance / "NetworkPolicy and AuthorizationPolicy pattern" rule 6 (and its repetition in section 7):** remove the conflicting namespace-vs-pod enrollment wording. Label the namespace `istio.io/dataplane-mode: ambient` when most of its pods have a reason, opt individual pods out with `istio.io/dataplane-mode: none`, or use pod-level opt-in when only a small part of the namespace qualifies; every pod in a labeled namespace must either have its own ALLOW policy (or be opted out) because of mesh-wide default deny; a namespace label also captures CronJobs, VolSync movers and other short-lived pods, so each phase must account for them. Remove "Enrollment target is the namespace" / "Switch a namespace only after every pod in it has its own ALLOW policy" / "defers namespace enrollment" phrasing; state Phase 0 is still pod-level with no namespace labels and later design phases perform the switches.
- **New section 8 ("Thanos stack enrollment"):** follow the content requirements in `docs/superpowers/plans/2026-12-21-istio-thanos.md` Task 6 Step 2, using the Step 1 audit: enrolled workloads/identities (query, router, ingestors, store, compact, receive-controller, both memcached; SAs; automount `false` except controller token retained), 8 ALLOW AuthorizationPolicies, 7 ambient-scoped transitional NetworkPolicies and why `thanos-query` has none, observed traffic matrix/boundary SNAT, validation commands including `up == 1` (not merely series existence), tenant freshness/no-warnings, historical read, per-store-pod cache hit/error checks, and approved Job-owned negative probes with cleanup, strict enrollment rollback order for the Thanos plan PRs (`memcached PR 5 → ingestors PR 4 → store/compact/controller PR 3 → query/router PR 2 → policies PR 1`, enrollment first/policies later; Thanos audit PR 6 is now this docs-only Phase 0 runbook PR, so docs revert first is a no-op), ztunnel resource watch, and the legacy external-dns/TLS/auth follow-up for query/plaintext remote-write (citing README/runbook guidance). Note all 8 Thanos workload kinds are now enrolled; no policy changes in the audit PR.
- **`TODO.md`:** update the Security-posture backlog "Policy coverage (one layer per workload)" bullet to match design rule 6 (namespace label when most pods qualify, pod-level opt-out `none`, every meshed pod needs its ALLOW policy, accounting for short-lived pods) so no conflicting "only after every pod has an ALLOW policy" wording remains; remove `thanos` from the still-unmeshed namespaces list now that all eight Thanos workload kinds are enrolled.
- **`application.istiod.yaml` comment (lines ~56–63, stale sentence at 62–63):** refresh the stale sentence "Until they do, this is inert apart from granting istiod `patch` on nodes." so it says Phase 0 adds the taint only to non-bootstrap new nodes via the external provisioning repo (using canonical `--register-with-taints=cni.istio.io/not-ready:NoSchedule`) and that istiod removes it once istio-cni and ztunnel are Ready; keep the comment-only change and do not alter `taint.enabled` or any value.

- [x] **Step 3: Validate the docs changes**

```bash
git diff --check
rg -n '28 ambient|27 Running|remain unmeshed pending the Thanos tasks|pre-staged and inert while those pods remain unmeshed|\(in progress\)' docs/istio-ambient-runbook.md
rg -n -U 'Enrollment target is the namespace|only after every\s+pod in it|defers namespace enrollment' docs/istio-ambient-runbook.md TODO.md
rg -n 'IstioPodNotCaptured|cni.istio.io/not-ready|35 ambient|34 Running|Thanos stack enrollment' docs/istio-ambient-runbook.md
git diff --stat
```

Expected: `git diff --check` clean; the first two `rg` commands return no matches (if an intentional historical quote remains, reword it; the `-U` pattern matches wrapped stale phrases but not the valid uninstall safeguard "only after every enrollment is reverted"); the third finds the new alert, taint, counts, and Thanos section; the diff touches `docs/istio-ambient-runbook.md`, `TODO.md`, and the comment-only `application.istiod.yaml` change.

- [x] **Step 4: Commit, push, and open the runbook PR**

```bash
set -euo pipefail
git add docs/istio-ambient-runbook.md TODO.md application.istiod.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
# If validate-helm exits non-zero SOLELY on the known pre-existing local Helm
# 3.14.3 failure on untouched immich/application.immich.yaml, record its output,
# then run the commit with `SKIP=helm-validate git commit ...`; CI validate-helm
# is authoritative. Do not continue past any other failure.
sh .ci/validate-helm.sh
git commit -m "docs(istio): record ambient roll-out Phase 0 audit"
git push -u origin docs/istio-rollout-phase-0-runbook
gh pr create --base main --head docs/istio-rollout-phase-0-runbook \
  --title "docs(istio): record ambient roll-out Phase 0 audit" \
  --body "Reconciles docs/istio-ambient-runbook.md sections 1-4 and 6 with live Phase 0 state and the roll-out completion design: Thanos memcached/ingestor enrollment + audit (section 8), live ambient pod count (35 at plan-time HPA minimums), 21 accepted AuthorizationPolicies, IstioPodNotCaptured capture alert and KSM intent metric source, Immich restart-annotation cleanup, new-node cni.istio.io/not-ready taint from the local k8s repo (non-bootstrap nodes only), and the namespace-vs-pod enrollment rule (namespace label with pod-level none opts-out). Updates TODO.md policy-coverage wording to match and refreshes the stale application.istiod.yaml node-untaint comment. No functional manifest changes. Spec: docs/superpowers/specs/2026-12-22-istio-ambient-rollout-completion-design.md"
```

- [x] **Step 5: Rollback instructions**

Docs and comment-only revert; no cluster behavior changes. If the audit later proves stale, re-run the read-only audit and correct the runbook rather than changing traffic policy.

**Completion gate:** PR merged; runbook sections 1–4/6 and new section 8 match the post-Tasks-1–4 live audit and design rules; stale counts/namespace wording removed; TODO wording aligned; `application.istiod.yaml` comment refreshed with no value change; no functional manifest changes in this PR.
