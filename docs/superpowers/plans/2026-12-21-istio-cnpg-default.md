# Enroll the default CloudNativePG cluster in Istio ambient Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Migrate CNPG `default` to a dedicated ServiceAccount, enroll its two instance pods and the Vikunja bootstrap Job in Istio ambient mode, and enforce L4 allowlists for Postgres, CNPG self-traffic, operator status, and Prometheus metrics without modifying the CNPG operator or monitoring stack.

**Architecture:** Pre-stage a dedicated ServiceAccount, a transitional source-specific Calico NetworkPolicy (outer HBONE TCP `15008` only for the meshed peers — same-namespace Vikunja app labels + bootstrap Job and the CNPG cluster selector — with inner ports allowed only for the unmeshed selectors being narrowed: operator `8000`, Prometheus `9187`, link-local probes `8000`), an inert Istio ALLOW AuthorizationPolicy, and bootstrap-Job enrollment while CNPG is unmeshed; migrate CNPG ServiceAccount and its operator-generated RoleBindings; then add pod-level ambient metadata and trigger one controlled CNPG rolling restart under the live mesh-wide default deny (`istio-system/allow-nothing`), which requires every enrolled workload to have its own ALLOW policy. Keep CNPG operator and Prometheus unmeshed; use explicit pod-CIDR `source.ipBlocks` rules only for their plaintext status/metrics ports and keep `5432` principal-only. Enrollment is pod-level today (no namespace label); the runbook's namespace enrollment target is deferred per runbook pattern rule 6.

**Spec:** `docs/superpowers/specs/2026-12-21-istio-cnpg-default-design.md`

> **Status (2026-12-22):** all four PRs are implemented and merged (#1823
> pre-stage, #1830 ServiceAccount migration, #1838 ambient enrollment, #1851
> audit, NetworkPolicy alignment, annotation removal, runbook). PR #1823
> originally merged the NetworkPolicy with the inner-port-paired shape
> (`5432`+`15008`, `5432`/`8000`+`15008`); PR #1851 narrowed
> `NetworkPolicy/cnpg-default` to the current runbook pattern (outer `15008`
> only for meshed sources). Enrollment is pod-level today; the runbook's
> namespace target is deferred.

**Tech Stack:** Istio 1.32.2 ambient (ztunnel, AuthorizationPolicy), CloudNativePG 1.31.0, Kubernetes 1.37.3, Calico NetworkPolicy, ArgoCD, Helm, kubeconform, pluto, promtool.

## Global Constraints

- **One PR per task.** Branch each task from current `origin/main`; open its PR, and do not start the next task until the previous PR is merged, ArgoCD-synced, and live verification passes. Never combine phases in one PR.
- **Git hygiene:** preserve unrelated working-tree changes; use an isolated worktree/branch; stage explicit paths only; never use blanket `git add`; never push to `main`.
- **Scope:** enroll only CNPG pods `default-1`/`default-2` and the Vikunja bootstrap Job; do not label namespace `default` or enroll `cnpg-controller-manager`, `barman-cloud`, `prometheus-*`, or other CNPG clusters. Pod-level staged enrollment is the current cluster state; the runbook's enrollment target is the namespace, deferred per runbook pattern rule 6 until every pod in the namespace has its own ALLOW policy (the `default` namespace is not a candidate today because most of its pods lack ALLOW policies). No waypoints, Gateway API, sidecars, or `PeerAuthentication`.
- **Identities:** Vikunja Deployment and bootstrap Job `cluster.local/ns/default/sa/vikunja`; CNPG `cluster.local/ns/default/sa/cnpg-default`; operator stays unmeshed. Existing Envoy/authz/Vikunja policies must not change.
- **CNPG ServiceAccount migration is permanent:** `spec.serviceAccountName` is immutable once set (absent -> `cnpg-default` is allowed; unsetting it requires recreating the Cluster). CNPG 1.31 `createRoleBinding` ignores `AlreadyExists` and will not update existing subjects (upstream #11332); pre-add the new SA subject to `RoleBinding/default` and `RoleBinding/default-barman-cloud`, then remove the old `default` subject after verification. RoleBinding names derive from the cluster name (`specs.CreateRoleBinding`), so those two binding names stay correct after switching SAs. **Keep `ServiceAccount/cnpg-default` in Git forever once `spec.serviceAccountName` is set:** after PR 2 merges, PR 1 is only partially revertible (policies/bootstrap-Job changes may be reverted; the SA manifest must remain or ArgoCD prune breaks future CNPG pods). Never revert `serviceAccountName`.
- **NetworkPolicy (transitional, runbook pattern rule 4b):** only source-specific ingress rules; no from-less rule/open `15008`, no egress rules; never pair an inner app port with `15008` for meshed sources (Calico sees only outer `15008` for HBONE — never the inner port or identity — and such a pairing fails open if ztunnel capture is lost). Target shape: same-namespace Vikunja app labels and `app.kubernetes.io/component=vikunja-bootstrap` -> `15008` only (inner `5432` enforced by AuthorizationPolicy principals); same-namespace `cnpg.io/cluster=default` -> `15008` only (inner `5432`/`8000` enforced by principals); `monitoring` Prometheus `app.kubernetes.io/name=prometheus` -> `9187`; `cnpg-system` `app.kubernetes.io/name=cloudnative-pg` -> `8000`; `ipBlock 169.254.7.127/32` -> `8000`. Historical note: PR #1823 merged this NetworkPolicy with the old inner-port-paired shape (`5432,15008` / `5432,8000,15008`); Task 4 narrows the live manifest to the target shape.
- **Policy guideline:** follow the runbook "NetworkPolicy and AuthorizationPolicy pattern": one policy layer per workload; AuthorizationPolicy ALLOW with principals + destination ports is the only access policy on a meshed workload; the mesh-wide `AuthorizationPolicy/allow-nothing` in `istio-system` is live and fail-closed (removing a sole ALLOW policy denies captured inbound traffic; removing `allow-nothing` restores default-allow); Calico's role for HBONE is outer `15008`/label admission only — record the denying layer rather than claiming Calico inner-port enforcement; `workloadSourceSpoofing` stays at its default (`Disabled`) unless RPF drops are observed, in which case add `workloadSourceSpoofing: Any` on `FelixConfiguration/default` and the narrow `192.168.224.0/20` PodCIDR annotation together plus an admission-restriction follow-up (never `0.0.0.0/0`).
- **AuthorizationPolicy:** `default/cnpg-default-allow` selects `cnpg.io/cluster: default`, ALLOW, exact rules: principal `cluster.local/ns/default/sa/vikunja` -> `5432`; principal `cluster.local/ns/default/sa/cnpg-default` -> `5432,8000`; `source.ipBlocks: 192.168.224.0/20` -> `8000,9187` (unmeshed operator/Prometheus; plaintext cannot match principals in ambient). Port `5432` is **principal-only** by decision and must have no ipBlock rule. Do not add from-less rules. CNPG 1.31 controller source uses only status port `8000`, but CNPG's `networking.md`/sample network policy and the repo `weknora` policy mention `8000` + `5432`; verify the operator->`5432` assumption live while restarting/reconciling the operator **before merging PR 1** (the NetworkPolicy's operator->`8000`-only restriction goes live in PR 1; repeat before PR 3 if operator/config changes) and stop/report if detected (do not broaden the policy without revising the design).
- **Prometheus selector:** keep the repo convention `app.kubernetes.io/name: prometheus` in `monitoring` (matches both `prom-kp-prometheus` and `prometheus-ext`; only `prom-kp-prometheus` selects the Postgres PodMonitor today).
- **Bootstrap Job:** pod template labels `app.kubernetes.io/component: vikunja-bootstrap` and `istio.io/dataplane-mode: ambient`; `serviceAccountName: vikunja`; `automountServiceAccountToken: false`. Existing script, SQL role, and `SSLMODE: disable` stay unchanged.
- **CNPG rollout:** changing `spec.inheritedMetadata.labels` patches pod labels in place (verified CNPG 1.31 `ReconcileMetadata`); trigger recreation with a committed `metadata.annotations.kubectl.kubernetes.io/restartedAt` value in PR 3 (verified CNPG source: `ClusterRestartAnnotationName` / `checkClusterHasDifferentRestartAnnotation`). The annotation is rollout-only; remove it in PR 4 after PR 3 verification (removal does not trigger a rollout because CNPG checks it only when present on the Cluster, and pods retain their annotation). Under in-pod capture, breakage can start at label-patch time before pod recreation; size the maintenance window for the full rollout (label patch -> replica recreation -> primary recreation) and watch for a wedge. Expect replica(s) rolled first, primary last; under `primaryUpdateMethod: switchover`, CNPG promotes the recreated replica before replacing the old primary (expect a brief switchover/connection reset, not an in-place primary restart) and refuses switchover until the target replica is Ready and streaming—never delete the primary while no ready streaming replica exists. Take a fresh backup/announce maintenance before PR 2 and PR 3.
- **Probe safety:** use the Job-owned helper from the `Temporary probe Job helper` section of `docs/superpowers/plans/2026-12-20-istio-ambient.md` (never bare Pods); never-true readinessGates, `automountServiceAccountToken: false`, bounded deadline, explicit cleanup. Probes reusing Vikunja/CNPG labels must be not-Ready so they never enter Service endpoints. Never print real certs, keys, tokens, or Secret values.
- **Validation gates:** stage explicit files (`git add <path>...`) before running validators so new untracked files are included in `git ls-files`-based kubeconform/pluto checks. Run `sh .ci/validate.sh`, `sh .ci/validate-pluto.sh`, and `.ci/validate-prom-rules.sh` where relevant; run `.ci/validate-helm.sh` for `application.vikunja.yaml` changes (CI is authoritative; local Helm 3.14.3 has a known pre-existing failure on untouched `immich/application.immich.yaml`, so use `SKIP=helm-validate` only for that pre-existing local failure). Capture actual command output in PR descriptions. Inspect all pods/nodes, not samples; record ztunnel workload/identity/denial evidence, not just HTTP statuses.
- **No real secrets:** obtain client cert/key files via `mktemp -d` chmod 700 from the Kubernetes Secret `homelab-pki/pki-nick-desktop` (keys `tls.crt`, `tls.key`), clean up afterward; never echo secret material.

## Review Focus

1. **CNPG Shared ServiceAccount / RoleBinding migration fails closed or leaves default SA privileged:** CNPG's `createRoleBinding` bug leaves `default` subject bound and denies the new SA API access; reverting PR 1 after PR 2 would also prune the permanent SA. Pinned in Task 2 by pre-add verification before merge, rollout SA/RBAC checks, `kubectl auth can-i` for both SAs, live secret reads, cleanup assertions, and explicit rollback instructions retaining the SA manifest.
2. **Authz ALLOW policy denies plaintext operator/Prometheus or opens DB port to plaintext:** ambient rejects non-mesh plaintext when only principals are used on `5432`, while an ipBlock on `5432` would let any PodCIDR plaintext through if NetworkPolicy drifted. Pinned in Task 1/3 by exact rule assertions, operator status/Prometheus `up`, pre-PR1 operator->`5432` verification, and negative plaintext/HBONE wrong-SA `5432` probes.
3. **CNPG NetworkPolicy misses outer 15008 for meshed peers, narrows the unmeshed ports wrongly, or misses link-local probes:** replication, peer isolation checks (inner HBONE `8000` is enforced by the AuthorizationPolicy principal, not NetworkPolicy), or kubelet probes fail, or `15008` is opened broadly. The live manifest still has the old inner-port-paired #1823 shape until Task 4 narrows it to outer-`15008`-only meshed rules. Pinned in Task 1/3 by exact NetworkPolicy assertions against the target shape, baseline probe-port check, pod readiness/Cluster Ready state, active streaming replication, all-pod checks, and in Task 4 by post-narrowing flow/denial verification.
4. **CNPG rollback or rolling update leaves mixed plaintext/HBONE state or wedges:** `inheritedMetadata` patches old pods in place before recreation, creating an HBONE-destination/no-listener window and a possible stalled rollout; `serviceAccountName` immutability and label non-removal also affect rollback. Pinned in Task 2/3 by pod recreation/SA checks, old-pod absence, ztunnel HBONE dump for both pods, immediate rollout monitoring with rollback-first wedge handling that never deletes the primary while no ready streaming replica exists, replica/primary restart tests, and rollback instructions that retain the SA and trigger recreation after label removal.
5. **Barman/backup or bootstrap hook breaks under HBONE:** plugin sidecar loses SA permissions, S3 egress or bootstrap Job hook fails, or hook Pod has wrong identity. Pinned in Task 1 by SA/label assertions and live hook Job, and in Task 3 by Barman WAL-archive logs/conditions, backup status, and hook/probe connectivity.

---

### Task 1: Pre-stage CNPG identity, NetworkPolicy, AuthorizationPolicy, and enroll bootstrap Job (PR 1)

> **Historical note (2026-12-21):** this task is complete — PR #1823 merged
> with the NetworkPolicy in the old inner-port-paired shape (`5432`+`15008`
> on the Vikunja/bootstrap rule and `5432`/`8000`+`15008` on the CNPG self
> rule). The YAML and assertions below show the target shape aligned with
> the current runbook "NetworkPolicy and AuthorizationPolicy pattern"
> (outer `15008` only for meshed sources); the live manifest does not match
> it until Task 4 narrows `cluster.default.yaml`.

**Files:**
- Modify: `cluster.default.yaml`
- Create: `istio-authorizationpolicy-cnpg-default.yaml`
- Modify: `application.vikunja.yaml`

**Interfaces:**
- Consumes: existing CNPG `Cluster/default` and `ServiceAccount/default`; existing `ServiceAccount/default/vikunja`; existing `docs/superpowers/plans/2026-12-20-istio-ambient.md` probe helper.
- Produces: `ServiceAccount/default/cnpg-default`; `NetworkPolicy/default/cnpg-default`; `AuthorizationPolicy/default/cnpg-default-allow` (inert until PR 3); ambient-labeled bootstrap Job pod with SA `vikunja`. Later tasks consume all four.

- [ ] **Step 1: Create branch from latest `origin/main` and capture baseline evidence**

```bash
git fetch origin
git switch -c feat/istio-cnpg-prestage origin/main
git branch --show-current
kubectl -n default exec default-1 -c postgres -- psql -U postgres -d postgres -Atc \
  "select coalesce(client_addr::text,'local'), usename, datname, state, application_name from pg_stat_activity where client_addr is not null order by 1,2,3;"
kubectl -n default get pods -l cnpg.io/cluster=default -o wide --show-labels
kubectl -n default get sa cnpg-default 2>&1 || true
kubectl -n default get rolebinding default default-barman-cloud -o json | jq -r '.items[]? | [.metadata.name, ([.subjects[] | .kind + ":" + .namespace + "/" + .name] | join(","))] | @tsv'
kubectl get ippool default-ipv4-ippool -o jsonpath='{.spec.cidr}{"\n"}'
kubectl -n default get pod default-1 -o json | jq -r '{sa:.spec.serviceAccountName,automount:.spec.automountServiceAccountToken,projectedToken:(.spec.volumes[]|select(.name=="kube-api-access")|.projected.sources[]|select(has("serviceAccountToken"))!=null),probes:{readiness:.spec.containers[0].readinessProbe,liveness:.spec.containers[0].livenessProbe,startup:.spec.containers[0].startupProbe},pluginInitProbe:(.spec.initContainers[]|select(.name=="plugin-barman-cloud")|.startupProbe)}'
kubectl get pods -A -l istio.io/dataplane-mode=ambient -o wide
kubectl get authorizationpolicy -A -o json | jq -r '.items[] | [.metadata.namespace, .metadata.name, ([.status.conditions[]? | .type+"="+.status] | join(","))] | @tsv'
```
Expected: only `default-2` streaming replication and `vikunja` DB connections; CNPG pods use SA `default`, pod-level `automount=false`, and have a projected `kube-api-access` token volume; CNPG network probes are all HTTPS GET port `8000` (plugin startup probe is exec/unix); IPPool CIDR is `192.168.224.0/20`; `cnpg-default` SA does not exist; ambient pods include the prior Envoy/authz/Vikunja workloads plus any unrelated new deployments (record baseline, do not disturb); existing AuthorizationPolicies show `ZtunnelAccepted=True` (precedent for accepting a pre-staged policy). Stop if any baseline assumption differs and report instead of proceeding. Save `client_addr` and ambient-pod baseline in the PR description.

Because the `cnpg-default` NetworkPolicy's operator->`8000`-only rule goes live in PR 1, perform the Task 3 Step 1 operator->`5432` live verification (restart `deployment/cnpg-controller-manager` while polling `pg_stat_activity`) **before merging PR 1** and record the output. If any operator-pod connection to `5432` appears, stop and revise the design instead of broadening the policy ad hoc.

- [ ] **Step 2: Add dedicated SA and NetworkPolicy to `cluster.default.yaml`**

Add the SA near the other Secrets at the top:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: cnpg-default
  namespace: default
automountServiceAccountToken: false
```

Append the NetworkPolicy after the `PodMonitor` (or at the end of the file):

```yaml
# Transitional CNPG NetworkPolicy (runbook "NetworkPolicy and
# AuthorizationPolicy pattern", rule 4b): meshed peers — Vikunja app labels,
# the bootstrap Job, and CNPG self — get only the HBONE outer port 15008;
# the inner workload ports (5432, 8000) are enforced by the CNPG
# AuthorizationPolicy principals and are never paired with 15008 (Calico
# sees only outer 15008 for HBONE and such a pairing fails open if ztunnel
# capture is lost). Inner ports appear only for the unmeshed callers being
# narrowed: the CNPG operator uses status port 8000, Prometheus scrapes
# metrics 9187, and kubelet probes are SNAT'd to 169.254.7.127 (bypass Istio
# policy enforcement but still need this rule). No from-less rules and no
# egress restriction.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: cnpg-default
  namespace: default
spec:
  podSelector:
    matchLabels:
      cnpg.io/cluster: default
  policyTypes:
    - Ingress
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: vikunja
              app.kubernetes.io/instance: vikunja
        - podSelector:
            matchLabels:
              app.kubernetes.io/component: vikunja-bootstrap
      ports:
        - protocol: TCP
          port: 15008
    - from:
        - podSelector:
            matchLabels:
              cnpg.io/cluster: default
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
          port: 9187
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: cnpg-system
          podSelector:
            matchLabels:
              app.kubernetes.io/name: cloudnative-pg
      ports:
        - protocol: TCP
          port: 8000
    - from:
        - ipBlock:
            cidr: 169.254.7.127/32
      ports:
        - protocol: TCP
          port: 8000
```

- [ ] **Step 3: Create `istio-authorizationpolicy-cnpg-default.yaml`**

```yaml
# L4 allowlist for the CNPG default cluster. HBONE callers are authenticated
# by SPIFFE principal. Non-mesh CNPG operator status (8000) and Prometheus
# metrics (9187) are plaintext: ambient cannot match principals/namespaces
# for them, so use the cluster PodCIDR ipBlock for those read-only ports only;
# the source-specific CNPG NetworkPolicy restricts plaintext pods. Port 5432
# intentionally has no ipBlock rule, so plaintext DB clients are rejected.
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: cnpg-default-allow
  namespace: default
spec:
  selector:
    matchLabels:
      cnpg.io/cluster: default
  action: ALLOW
  rules:
    - from:
        - source:
            principals:
              - cluster.local/ns/default/sa/vikunja
      to:
        - operation:
            ports:
              - "5432"
    - from:
        - source:
            principals:
              - cluster.local/ns/default/sa/cnpg-default
      to:
        - operation:
            ports:
              - "5432"
              - "8000"
    - from:
        - source:
            ipBlocks:
              - 192.168.224.0/20
      to:
        - operation:
            ports:
              - "8000"
              - "9187"
```

- [ ] **Step 4: Enroll the Vikunja bootstrap hook Job**

In `application.vikunja.yaml`, make an **additive** update to the `additionalObjects` bootstrap Job template: add the two pod template labels and the two pod-spec fields below to the existing template (preserve the existing `template.spec.securityContext`, initContainers, containers, env, script, volumes, and hook annotations). Update the surrounding comments that say it stays non-ambient. The changed portions are:

```yaml
              template:
                metadata:
                  labels:
                    app.kubernetes.io/component: vikunja-bootstrap
                    istio.io/dataplane-mode: ambient
                spec:
                  automountServiceAccountToken: false
                  serviceAccountName: vikunja
                  # existing securityContext, restartPolicy, initContainers,
                  # containers, env, and volumes remain unchanged
```

Do not replace the spec or drop `securityContext`; add only the labels, `automountServiceAccountToken`, and `serviceAccountName`. Update the top comment in the vikunja values to say the bootstrap hook Job now enrolls with SA `vikunja` and the `app.kubernetes.io/component: vikunja-bootstrap` label.

- [ ] **Step 5: Stage explicit files, assert manifests, and validate**
Stage the three explicit files BEFORE kubeconform/pluto so the new untracked AuthorizationPolicy is included in the `git ls-files`-based checks:
```bash
git add cluster.default.yaml istio-authorizationpolicy-cnpg-default.yaml application.vikunja.yaml
git diff --cached --check
yq ea 'select(.kind=="ServiceAccount" and .metadata.name=="cnpg-default") | [.automountServiceAccountToken, .metadata.namespace] | @tsv' cluster.default.yaml
yq ea 'select(.kind=="NetworkPolicy" and .metadata.name=="cnpg-default") | .spec | @json' cluster.default.yaml
yq ea 'select(.kind=="AuthorizationPolicy" and .metadata.name=="cnpg-default-allow") | .spec | @json' istio-authorizationpolicy-cnpg-default.yaml
yq '.spec.source.helm.valuesObject.additionalObjects[] | select(.kind=="Job") | .spec.template.metadata.labels' application.vikunja.yaml
yq '.spec.source.helm.valuesObject.additionalObjects[] | select(.kind=="Job") | [.spec.template.spec.serviceAccountName, .spec.template.spec.automountServiceAccountToken] | @tsv' application.vikunja.yaml
test "$(yq ea '[select(.kind=="NetworkPolicy") | .spec.ingress[] | select(has("from")|not)] | length' cluster.default.yaml)" -eq 0
test "$(yq ea 'select(.kind=="NetworkPolicy" and .metadata.name=="cnpg-default") | [.spec.ingress[] | select(.from[]?.podSelector.matchLabels["cnpg.io/cluster"] == "default") | .ports[].port] | join(",")' cluster.default.yaml)" = "15008"
test "$(yq ea 'select(.kind=="NetworkPolicy" and .metadata.name=="cnpg-default") | [.spec.ingress[] | select(.from[]?.podSelector.matchLabels["app.kubernetes.io/name"] == "vikunja") | .ports[].port] | join(",")' cluster.default.yaml)" = "15008"
test "$(yq ea 'select(.kind=="NetworkPolicy" and .metadata.name=="cnpg-default") | .spec.ingress[] | select(.from[]?.ipBlock.cidr != null) | .ports[].port' cluster.default.yaml)" = "8000"
sh .ci/validate.sh
sh .ci/validate-pluto.sh
# For the Helm values change, run validate-helm. Local Helm 3.14.3 has a known
# pre-existing failure only on untouched immich/application.immich.yaml; if that
# is the only failure, record the output and rely on CI validate-helm.
sh .ci/validate-helm.sh
```
Expected: staged diff check clean; SA `false default`; NetworkPolicy matches the target shape — meshed-peer rules (Vikunja/bootstrap and CNPG self) carry only `15008`, inner ports appear only on the unmeshed operator `8000`, Prometheus `9187`, and link-local `8000` rules, and there is no from-less rule; AuthorizationPolicy exact 3 rules and 2 principals; Job labels include both ambient and bootstrap component; Job SA `vikunja`, automount `false`; Job template securityContext/containers/script unchanged; validate.sh and validate-pluto exit 0; validate-helm passes, or its only failure is the pre-existing immich/Helm 3.14.3 case (record actual output and use `SKIP=helm-validate` for the local commit hook in that case).

- [ ] **Step 6: Commit, push, open PR 1**

```bash
git diff --cached --check
git commit -m "feat(istio): pre-stage CNPG network and authorization policy"
git push -u origin feat/istio-cnpg-prestage
gh pr create --base main --head feat/istio-cnpg-prestage --title "feat(istio): pre-stage CNPG network and authorization policy" --body "Adds dedicated SA cnpg-default, source-specific CNPG NetworkPolicy, inert ALLOW AuthorizationPolicy cnpg-default-allow, and enrolls the Vikunja bootstrap hook Job with SA vikunja. CNPG pods remain unmeshed; policies are staged for the later enrollment PR. Spec: docs/superpowers/specs/2026-12-21-istio-cnpg-default-design.md"
```

- [ ] **Step 7: Post-merge live verification**

Wait for root ArgoCD app `vmubtkube-a` Synced/Healthy and sync of the `vikunja` child app/hook Job. Then run:

```bash
kubectl -n default get sa cnpg-default -o jsonpath='{.automountServiceAccountToken}{"\n"}'
kubectl -n default get networkpolicy cnpg-default -o yaml | yq '.spec'
kubectl -n default get authorizationpolicy cnpg-default-allow -o yaml | yq '.spec, .status.conditions'
kubectl -n default get pods -l cnpg.io/cluster=default -o custom-columns='NAME:.metadata.name,SA:.spec.serviceAccountName,AUTOMOUNT:.spec.automountServiceAccountToken,AMBIENT:.metadata.labels.istio\.io/dataplane-mode,READY:.status.containerStatuses[*].ready'
kubectl -n default get job vikunja-bootstrap-user -o json | jq -r '[.status.succeeded,.status.failed] | @tsv'
kubectl -n default get pods -l job-name=vikunja-bootstrap-user -o custom-columns='NAME:.metadata.name,SA:.spec.serviceAccountName,AMBIENT:.metadata.labels.istio\.io/dataplane-mode,COMPONENT:.metadata.labels.app\.kubernetes\.io/component,STATUS:.status.phase'
kubectl -n default logs job/vikunja-bootstrap-user --tail=30
kubectl -n default exec default-1 -c postgres -- psql -U postgres -d postgres -Atc "select client_addr, application_name, state from pg_stat_replication;"
kubectl -n default get cluster default -o jsonpath='{.status.phase}{"\t"}{.status.readyInstances}{"\n"}'
kubectl -n cnpg-system logs deploy/cnpg-controller-manager --since=10m | tail -40
```
Also verify Vikunja HTTP via client certificate (extract public client cert/key to a temporary `mktemp -d` chmod 700, never print content): `/api/v1/projects` returns 200; certless returns 403 with `x-envoy-response-flags: UAEX`; Prometheus target for `default` Postgres is up; Barman WAL archive logs have no new errors; CNPG pods still use SA `default` and have no ambient label; the pre-staged AuthorizationPolicy exists with `ZtunnelAccepted=True` (accepted/inert; `kubectl -n default get authorizationpolicy cnpg-default-allow -o yaml | yq '.status.conditions'`) and CNPG remains unmeshed. Run one Job-owned negative probe using the previous plan's helper:
- non-ambient Job with no matching CNPG NetworkPolicy labels attempting TCP `default-rw.default.svc.cluster.local:5432` (`registry.apps.nickv.me/library/busybox:1.38.0`, `nc -w 5 default-rw.default.svc.cluster.local 5432`); expected failed/timeout due NetworkPolicy; inspect Calico policy logs/counters for the source pod (plaintext destination is unmeshed, so ztunnel is not the enforcement layer here); delete the Job afterward.
- Re-run the `pg_stat_activity` query and save actual observed callers for PR 2/4. Report any unexpected caller and stop.

- [ ] **Step 8: Rollback (only if needed before PR 3)**
If PR 2 has not been applied, revert PR 1 via Git; delete the CNPG NetworkPolicy/AuthorizationPolicy via sync; confirm bootstrap Job returns to its prior non-ambient default-SA spec; CNPG remains unmeshed on its existing SA. If PR 2 has already been applied, never remove `ServiceAccount/cnpg-default` from Git: revert only the NetworkPolicy, AuthorizationPolicy, and bootstrap-Job changes, keeping the SA manifest; confirm CNPG remains healthy on `cnpg-default` and unmeshed. Do not touch PR 2.

**Completion gate:** PR 1 merged; ArgoCD Synced; SA/NetworkPolicy/AuthorizationPolicy present; bootstrap Job hook succeeded with new labels/SA; CNPG plaintext traffic still healthy; negative probe denied by NetworkPolicy; no probe Jobs remain.

---

### Task 2: Migrate CNPG to dedicated ServiceAccount (PR 2)

**Files:**
- Modify: `cluster.default.yaml` (Cluster `spec.serviceAccountName: cnpg-default`; comment about immutable field and operator RoleBinding bug)

**Interfaces:**
- Consumes: `ServiceAccount/default/cnpg-default` from PR 1; operator RoleBindings `default` and `default-barman-cloud`.
- Produces: CNPG instance pods using `serviceAccountName: cnpg-default` and both RoleBindings bound to that SA; CNPG still unmeshed; permission checks pass.

- [ ] **Step 1: Create branch from latest `origin/main`**

```bash
git fetch origin
git switch -c feat/istio-cnpg-sa origin/main
kubectl -n default get sa cnpg-default -o name
kubectl -n default get cluster default -o jsonpath='{.spec.serviceAccountName}{"\n"}'
kubectl -n default get pods -l cnpg.io/cluster=default -o json | jq -r '.items[] | [.metadata.name,.spec.serviceAccountName,.spec.automountServiceAccountToken,([.spec.volumes[]|select(.name=="kube-api-access")|.projected.sources[]?|select(has("serviceAccountToken"))]|length>0)] | @tsv'
kubectl -n default get rolebinding default default-barman-cloud -o json | jq -r '.items[] | [.metadata.name, ([.subjects[] | .kind + ":" + .namespace + "/" + .name] | join(","))] | @tsv'
```
Expected: SA exists; cluster has no `serviceAccountName` yet; both CNPG pods currently have pod-level `automount=false` and a projected service-account token volume; both operator-generated RoleBindings are named `default` and `default-barman-cloud` (cluster-name-derived, not SA-derived). Stop and report if `automount` is not false or projected token is absent, because changing SA could remove API tokens.

- [ ] **Step 2: Edit `cluster.default.yaml` and validate**

Add under `spec:` of the CNPG `Cluster`, with an explanatory comment:

```yaml
  # Dedicated workload identity for ambient AuthorizationPolicy. This field is
  # immutable once set (do not remove in rollback without recreating the
  # cluster). CNPG 1.31's createRoleBinding is create-only, so existing
  # RoleBindings must be pre-patched before this change; see the plan.
  serviceAccountName: cnpg-default
```

Run:
```bash
kubectl -n default patch cluster.postgresql.cnpg.io default --dry-run=server --type=merge -p '{"spec":{"serviceAccountName":"cnpg-default"}}' -o name
yq ea 'select(.kind=="Cluster" and .metadata.name=="default") | .spec.serviceAccountName' cluster.default.yaml
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git diff --check
```
Expected: server dry-run prints `cluster.postgresql.cnpg.io/default` and the standard webhook warning `Warning: This cluster has no synchronous replication configured. A primary failure can cause data loss...` (pre-existing cluster config; not caused by this change); yq `cnpg-default`; validators pass; diff clean.

- [ ] **Step 3: Open PR 2 and run CI before touching live RBAC**

```bash
git add cluster.default.yaml
git commit -m "feat(istio): migrate default CNPG cluster to dedicated ServiceAccount"
git push -u origin feat/istio-cnpg-sa
gh pr create --base main --head feat/istio-cnpg-sa --title "feat(istio): migrate default CNPG cluster to dedicated ServiceAccount" --body "Sets spec.serviceAccountName: cnpg-default for the default CNPG cluster; ambient labels are deferred to PR 3. Requires pre-patching both CNPG RoleBindings to include cnpg-default before merge because CNPG 1.31 createRoleBinding is create-only (#11332). Spec: docs/superpowers/specs/2026-12-21-istio-cnpg-default-design.md"
```

- [ ] **Step 4: Pre-patch both operator RoleBindings immediately before merge**

Inspect current subjects first (do not print Secrets):
```bash
kubectl -n default get rolebinding default default-barman-cloud -o json | jq -r '.items[] | [.metadata.name, ([.subjects[] | .kind + ":" + .namespace + "/" + .name] | join(","))] | @tsv'
kubectl -n default get rolebinding default default-barman-cloud -o yaml > /tmp/cnpg-rolebindings-before-pr2.yaml
kubectl -n default patch rolebinding default --type=json -p='[{"op":"add","path":"/subjects/-","value":{"kind":"ServiceAccount","name":"cnpg-default","namespace":"default"}}]'
kubectl -n default patch rolebinding default-barman-cloud --type=json -p='[{"op":"add","path":"/subjects/-","value":{"kind":"ServiceAccount","name":"cnpg-default","namespace":"default"}}]'
kubectl -n default get rolebinding default default-barman-cloud -o json | jq -r '.items[] | [.metadata.name, ([.subjects[] | .kind + ":" + .namespace + "/" + .name] | join(","))] | @tsv'
```
Expected: each RoleBinding lists both `ServiceAccount:default/default` and `ServiceAccount:default/cnpg-default`. Do this only after PR 2 CI is green and immediately before merge; wait for PR 2 to merge. Do not print RoleBinding contents beyond subjects.

- [ ] **Step 5: Post-merge verification**

```bash
kubectl -n default get pods -l cnpg.io/cluster=default -o wide --show-labels
kubectl -n default get pods -l cnpg.io/cluster=default -o custom-columns='NAME:.metadata.name,SA:.spec.serviceAccountName,AUTOMOUNT:.spec.automountServiceAccountToken,AMBIENT:.metadata.labels.istio\.io/dataplane-mode,READY:.status.containerStatuses[*].ready'
kubectl -n default get cluster default -o jsonpath='{.status.phase}{"\t"}{.status.readyInstances}{"\t"}{.status.currentPrimary}{"\n"}'
kubectl -n default exec default-1 -c postgres -- psql -U postgres -d postgres -Atc "select client_addr, application_name, state from pg_stat_replication;"
kubectl -n cnpg-system logs deploy/cnpg-controller-manager --since=15m | tail -80
```
Expected: rolling update replaced `default-2` then `default-1` (both Ready, phase healthy, readyInstances 2); both pods `SA=cnpg-default`, `AUTOMOUNT=false`, no ambient label; `pg_stat_replication` shows `default-2` streaming; operator logs show no status/API errors. Run Vikunja HTTP checks (valid client cert `/api/v1/projects` 200, certless 403 UAEX), Prometheus target up, Barman WAL archive logs healthy, and `pg_stat_activity` actual callers unchanged. If anything fails, investigate before cleanup; do not roll back `serviceAccountName`.

- [ ] **Step 6: Clean up old `default` SA subjects in RoleBindings**

After confirming new pods and backups work:
```bash
kubectl -n default get rolebinding default default-barman-cloud -o json | jq -r '.items[] | [.metadata.name, ([.subjects[] | .kind + ":" + .namespace + "/" + .name] | join(","))] | @tsv'
kubectl -n default patch rolebinding default --type=json -p='[{"op":"replace","path":"/subjects","value":[{"kind":"ServiceAccount","name":"cnpg-default","namespace":"default"}]}]'
kubectl -n default patch rolebinding default-barman-cloud --type=json -p='[{"op":"replace","path":"/subjects","value":[{"kind":"ServiceAccount","name":"cnpg-default","namespace":"default"}]}]'
kubectl -n default get rolebinding default default-barman-cloud -o json | jq -r '.items[] | [.metadata.name, ([.subjects[] | .kind + ":" + .namespace + "/" + .name] | join(","))] | @tsv'
kubectl auth can-i get secret/postgres-vikunja-user -n default --as=system:serviceaccount:default:cnpg-default
kubectl auth can-i get secret/postgres-vikunja-user -n default --as=system:serviceaccount:default:default
kubectl auth can-i get secret/s3-cnpg-default -n default --as=system:serviceaccount:default:cnpg-default
kubectl auth can-i get secret/s3-cnpg-default -n default --as=system:serviceaccount:default:default
```
Expected: both RoleBindings list only `ServiceAccount:default/cnpg-default`; `can-i` returns `yes` for `cnpg-default` and `no` for `default` on both secrets. Recheck app/replication/metrics and Barman archive after cleanup; record results in PR 2. Confirm `ServiceAccount/cnpg-default` remains in Git and cluster; after this point PR 1 rollback must keep the SA manifest.

**Completion gate:** PR 2 merged; both CNPG pods on `cnpg-default` (still non-ambient); RoleBindings only bind `cnpg-default`; operator/Prometheus/backup/app/replication healthy; `serviceAccountName` immutability documented.

---

### Task 3: Enroll CNPG pods in ambient mode (PR 3)

**Files:**
- Modify: `cluster.default.yaml` (add `spec.inheritedMetadata.labels` ambient + `metadata.annotations.kubectl.kubernetes.io/restartedAt` timestamp; comments)

**Interfaces:**
- Consumes: SA/RoleBindings from PR 2; NetworkPolicy, AuthorizationPolicy, and bootstrap Job enrollment from PR 1; existing ztunnel/CNI.
- Produces: both CNPG pods recreated with SA `cnpg-default`, ambient label, and HBONE capture; verified traffic, replication, backups, metrics, and negative policy probes.

- [ ] **Step 1: Create branch from latest `origin/main` and snapshot pre-enrollment state**

```bash
git fetch origin
git switch -c feat/istio-cnpg-ambient origin/main
kubectl -n default get pods -l cnpg.io/cluster=default -o custom-columns='NAME:.metadata.name,SA:.spec.serviceAccountName,AMBIENT:.metadata.labels.istio\.io/dataplane-mode,READY:.status.containerStatuses[*].ready,CREATED:.metadata.creationTimestamp'
kubectl -n default get authorizationpolicy cnpg-default-allow -o jsonpath='{.status.conditions[?(@.type=="ZtunnelAccepted")].status}{"\n"}'
kubectl -n default get cluster default -o jsonpath='{.status.phase}{"\t"}{.status.readyInstances}{"\n"}'
kubectl -n cnpg-system get pods -l app.kubernetes.io/name=cloudnative-pg -o wide
```
Expected: both pods SA `cnpg-default`, no ambient label; policy `ZtunnelAccepted=True`; cluster healthy. Confirm a recent backup/WAL archive before changing pods; record current primary.

Before changing the Cluster, verify the operator->`5432` assumption from the CNPG 1.31 source/docs conflict: restart the operator in the maintenance window while polling `pg_stat_activity` for unexpected clients:
```bash
primary=$(kubectl -n default get cluster default -o jsonpath='{.status.currentPrimary}')
echo "polling primary: $primary"
kubectl -n cnpg-system rollout restart deployment/cnpg-controller-manager
for i in $(seq 1 120); do
  kubectl -n default exec "$primary" -c postgres -- psql -U postgres -d postgres -Atc "select coalesce(client_addr::text,'local'), usename, datname, state, application_name from pg_stat_activity where client_addr is not null order by 1,2,3;" | sort -u
  sleep 0.5
done | sort -u | tee /tmp/cnpg-pg-clients-pr3.txt
```
Expected: only the other instance's streaming replication and `vikunja` connections (no operator pod IP or other client). If any unexpected client appears, stop and amend the design/ask before PR 3 (do not add an operator `ipBlock` on `5432` ad hoc).

- [ ] **Step 2: Edit `cluster.default.yaml`**

Add to Cluster `metadata.annotations`, **preserving the existing** `argocd.argoproj.io/sync-options: Prune=confirm` annotation (do not treat it as new):
```yaml
  annotations:
    argocd.argoproj.io/sync-options: Prune=confirm
    kubectl.kubernetes.io/restartedAt: "2026-12-21T06:00:00Z"
```
(Use the actual UTC timestamp at PR creation; any unique value that differs from the existing pod annotation triggers the CNPG rolling restart; verified CNPG 1.31 source checks `kubectl.kubernetes.io/restartedAt` via `ClusterRestartAnnotationName` and `checkClusterHasDifferentRestartAnnotation`. This annotation is rollout-only and will be removed in PR 4 after verification.) Add under Cluster `spec`:
```yaml
  # Patches pod labels via CNPG metadata reconciliation and recreates pods via
  # the restartedAt annotation so CNI captures them at creation.
  inheritedMetadata:
    labels:
      istio.io/dataplane-mode: ambient
```
Do not add `automountServiceAccountToken` or change CNPG resources/ports.

- [ ] **Step 3: Assert and validate**

```bash
yq ea 'select(.kind=="Cluster" and .metadata.name=="default") | [.metadata.annotations["kubectl.kubernetes.io/restartedAt"], .spec.inheritedMetadata.labels["istio.io/dataplane-mode"], .spec.serviceAccountName] | @tsv' cluster.default.yaml
yq ea 'select(.kind=="NetworkPolicy" and .metadata.name=="cnpg-default") | .spec.ingress[] | .ports[].port' cluster.default.yaml | sort -u
yq ea 'select(.kind=="AuthorizationPolicy" and .metadata.name=="cnpg-default-allow") | .spec.rules | length' istio-authorizationpolicy-cnpg-default.yaml
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git diff --check
```
Expected: timestamp non-empty; label `ambient`; SA `cnpg-default`; NetworkPolicy shows the live #1823 shape (ports include `5432,8000,9187,15008`; historical — Task 4 narrows it to the target outer-`15008`-only meshed rules); authz rules length 3; validators pass.

- [ ] **Step 4: Commit, push, open PR 3**

```bash
git add cluster.default.yaml
git commit -m "feat(istio): enroll default CNPG cluster in ambient mode"
git push -u origin feat/istio-cnpg-ambient
gh pr create --base main --head feat/istio-cnpg-ambient --title "feat(istio): enroll default CNPG cluster in ambient mode" --body "Adds inheritedMetadata ambient label and restartedAt rollout trigger to default CNPG cluster; uses pre-staged SA, NetworkPolicy, and AuthorizationPolicy from PR 1 and dedicated SA from PR 2. Spec: docs/superpowers/specs/2026-12-21-istio-cnpg-default-design.md"
```

- [ ] **Step 5: Post-merge rollout and positive verification**

Wait for ArgoCD root Synced/Healthy and CNPG rolling update to finish. **Watch immediately after sync:** CNPG patches the ambient label onto existing pods before recreating them, so breakage can start at label-patch time (see Global Constraints). Confirm pod `creationTimestamp`s change immediately. Under `primaryUpdateMethod: switchover`, CNPG promotes the recreated replica and only then recreates the old primary; it delays switchover until the target replica is Ready and streaming, so do not delete the primary pod while no ready streaming replica exists. If the recreated replica is not Ready, wait at least `startDelay` (300s) plus WAL catch-up, inspect CNPG/replica/ztunnel logs, and if still wedged roll back enrollment (remove the ambient `inheritedMetadata` label and trigger a fresh controlled restart with a new `restartedAt` value) or recreate only the wedged replica; record timings. Expect replicas first, then primary switchover and old-primary recreation; expect a brief switchover/connection reset rather than an in-place primary restart. Run:

```bash
kubectl -n default get pods -l cnpg.io/cluster=default -o wide --show-labels
kubectl -n default get pods -l cnpg.io/cluster=default -o custom-columns='NAME:.metadata.name,SA:.spec.serviceAccountName,AMBIENT:.metadata.labels.istio\.io/dataplane-mode,READY:.status.containerStatuses[*].ready,CREATED:.metadata.creationTimestamp'
kubectl -n default get cluster default -o jsonpath='{.status.phase}{"\t"}{.status.readyInstances}{"\t"}{.status.currentPrimary}{"\n"}'
kubectl -n default get authorizationpolicy cnpg-default-allow -o yaml | yq '.spec, .status.conditions'
primary=$(kubectl -n default get cluster default -o jsonpath='{.status.currentPrimary}')
kubectl -n default exec "$primary" -c postgres -- psql -U postgres -d postgres -Atc "select client_addr, application_name, state, sync_state from pg_stat_replication;"
kubectl -n default exec "$primary" -c postgres -- psql -U postgres -d postgres -Atc "select slot_name, active, plugin from pg_replication_slots;"
kubectl -n cnpg-system logs deploy/cnpg-controller-manager --since=15m | tail -80
kubectl -n default logs -l cnpg.io/cluster=default --all-containers --since=15m --tail=80 | grep -Ei 'error|fail|denied|archive' || true
```
Inspect ztunnel config dump without printing certificates (any one ztunnel pod serializes the cluster-wide workload store; if rows are missing, repeat on another ztunnel pod):
```bash
zpod=$(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
kubectl -n istio-system port-forward pod/$zpod 15000:15000 >/tmp/zt-cnpg-pf.log 2>&1 &
ztpid=$!
sleep 1
curl -s http://127.0.0.1:15000/config_dump | jq -r '.workloads[] | select(.namespace=="default" and (.name=="default-1" or .name=="default-2")) | [.namespace,.name,.serviceAccount,.protocol] | @tsv'
kill $ztpid
```
Expected: both CNPG pods have SA `cnpg-default`, `ambient` label, Ready; ztunnel shows both `HBONE` with `serviceAccount=cnpg-default`; Cluster Ready/healthy/readyInstances 2; replication active (`streaming`); policy `ZtunnelAccepted=True`; operator logs no status errors; Barman/plugin logs and `ContinuousArchiving`/`LastBackupSucceeded` conditions show successful WAL archive/backup (explicit pass criterion; barman-cloud Operator Deployment must not show connection errors); Vikunja `/api/v1/info`, `/api/v1/projects`, `/api/v1/user` return 200 with client cert and certless returns 403 `UAEX`; Prometheus query for Postgres target `up == 1` (use port-forward on `prom-kp-prometheus`); all other ambient pods remain healthy. Positive evidence for `default/sa/vikunja` → `5432` HBONE is the app HTTP/DB checks plus ztunnel `info access connection complete` logs showing `src.identity="spiffe://cluster.local/ns/default/sa/vikunja"`, `dst.hbone_addr=...:5432`, and `direction=inbound/outbound` (record actual lines); also confirm the bootstrap hook Job still completes if a subsequent ArgoCD sync runs it. Inventory objects carrying the inherited ambient label (`kubectl -n default get all,pvc,pdb -l istio.io/dataplane-mode=ambient -o name`) and record the future-operator-generated-Job caveat. Do not print secret values.

- [ ] **Step 6: Negative probes and replication/failover checks**

Use the Job-owned helper from `docs/superpowers/plans/2026-12-20-istio-ambient.md`, with `automountServiceAccountToken: false`, never-true readinessGate, bounded deadline, cleanup. Use `busybox:1.38.0` (`registry.apps.nickv.me/library/busybox:1.38.0`) with `nc -w 5 default-rw.default.svc.cluster.local 5432`:
1. Plaintext source with allowed NetworkPolicy labels but no ambient label:
   `NAME=cnpg-deny-plaintext-vikunja`, namespace `default`, labels `app.kubernetes.io/name=vikunja,app.kubernetes.io/instance=vikunja`, SA `default`. Expected: fails/connection reset; ztunnel deny log shows policy rejection and no identity on `:5432`.
2. HBONE wrong identity with allowed labels:
   `NAME=cnpg-deny-hbone-defaultsa`, namespace `default`, labels `istio.io/dataplane-mode=ambient,app.kubernetes.io/name=vikunja,app.kubernetes.io/instance=vikunja`, SA `default`. Expected: fails; ztunnel deny log shows source identity `spiffe://cluster.local/ns/default/sa/default` rejected on `:5432` (principal mismatch), proving HBONE identity required.
Positive path evidence is the Vikunja app HTTP/DB checks and the ztunnel completed-connection log with source identity `spiffe://cluster.local/ns/default/sa/vikunja` and `dst.hbone_addr=...:5432`; a separate busybox `nc` positive probe is not needed and its exit semantics are ambiguous.
Check probe Jobs are deleted afterward and production pods/Service endpoints unchanged. Also check ztunnel logs across all ztunnel pods (`kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=15m --tail=300 | grep -Ei 'allow policies exist|denied|error=|hbone|5432'`) and record actual denial/allowed evidence.

Replication/rejoin test:
```bash
primary=$(kubectl -n default get cluster default -o jsonpath='{.status.currentPrimary}')
replica=$(kubectl -n default get pods -l cnpg.io/cluster=default -o json | jq -r --arg p "$primary" '.items[] | select(.metadata.name != $p) | .metadata.name)
kubectl -n default delete pod "$replica"
# wait for recreated replica to be Ready and replication active; inspect its SA/label and ztunnel HBONE
kubectl -n default get pods -l cnpg.io/cluster=default -o wide
kubectl -n default exec "$primary" -c postgres -- psql -U postgres -d postgres -Atc "select client_addr, application_name, state from pg_stat_replication;"
```
Expected: replica returns Ready with `cnpg-default`/ambient label, ztunnel shows HBONE, replication resumes. For a planned failover check in a maintenance window, confirm the replica is Ready and streaming, take a fresh backup, then delete the primary pod, wait for promotion/rejoin and app reconnection, and verify both pods again; record outcome. If any probe/failover fails, do not broaden policies: collect ztunnel/Calico/CNPG logs and stop.

- [ ] **Step 7: Rollback for PR 3**
CNPG does not remove labels from existing pods when `spec.inheritedMetadata` labels are deleted. Do not rely on a plain git revert alone: remove the ambient `inheritedMetadata` label and trigger a new rolling restart (change `metadata.annotations.kubectl.kubernetes.io/restartedAt` to a new unique timestamp; if PR 4 already removed the annotation, add a new timestamp temporarily) so CNPG recreates pods without the ambient label; wait for old pods to disappear and verify new pods are non-ambient with SA `cnpg-default`. Complete this rollout before reverting PR 1 policies: under mesh-wide default-deny (`istio-system/allow-nothing`), removing the sole CNPG ALLOW policy while pods remain enrolled denies captured inbound traffic (fail-closed), not default-allow. Remove any temporary restart annotation after rollback completes. Keep PR 2; if rolling back PR 1, keep the `ServiceAccount/cnpg-default` manifest in Git and revert only policies/bootstrap-Job changes. After rollback verify app/replication/backup/metrics. Never remove `serviceAccountName: cnpg-default`.

**Completion gate:** PR 3 merged; both CNPG pods HBONE with `cnpg-default`; policy attached; app/replication/backup/metrics/operator/probes verified; no probe Jobs left; all pods/nodes checked.

---

### Task 4: Audit, align the CNPG NetworkPolicy, remove rollout-only restart annotation, and update runbook (PR 4)

**Files:**
- Modify: `cluster.default.yaml` (narrow `NetworkPolicy/cnpg-default` to the target shape — outer TCP `15008` only for the meshed same-namespace Vikunja/bootstrap and CNPG-self rules, preserving the unmeshed operator `8000`, Prometheus `9187`, and link-local `8000` rules; remove the rollout-only `kubectl.kubernetes.io/restartedAt` annotation added in PR 3; no other manifest changes unless audit finds an unexpected caller, in which case stop and report)
- Modify: `docs/istio-ambient-runbook.md`

**Interfaces:**
- Consumes: live CNPG enrollment and policy state from PR 1–PR 3; the live `NetworkPolicy/cnpg-default` with the old inner-port-paired #1823 shape; rollout-only `restartedAt` annotation from PR 3.
- Produces: `NetworkPolicy/cnpg-default` narrowed to the current runbook pattern (outer `15008`-only meshed rules; inner ports only for the unmeshed operator/Prometheus/link-local selectors); documented CNPG enrollment, policy table, observed traffic matrix, validation/rollback notes; rollout-only annotation removed without pod recreation; no other manifest changes unless the audit finds an unexpected caller (then stop and amend the design instead).

- [ ] **Step 1: Create branch from latest `origin/main`, snapshot pod identities, and run stack audit**

```bash
git fetch origin
git switch -c chore/istio-cnpg-cleanup origin/main
kubectl -n default get pods -l cnpg.io/cluster=default -o json | jq -r '.items[] | [.metadata.name,.metadata.uid,.metadata.creationTimestamp] | @tsv' | sort | tee /tmp/cnpg-pods-before-pr4.txt
kubectl -n default get cluster default -o jsonpath='{.metadata.annotations.kubectl\.kubernetes\.io/restartedAt}{"\n"}'
primary=$(kubectl -n default get cluster default -o jsonpath='{.status.currentPrimary}')
kubectl -n default exec "$primary" -c postgres -- psql -U postgres -d postgres -Atc "select coalesce(client_addr::text,'local'), usename, datname, state, application_name from pg_stat_activity where client_addr is not null order by 1,2,3;"
kubectl -n default exec "$primary" -c postgres -- psql -U postgres -d postgres -Atc "select client_addr, application_name, state, sync_state from pg_stat_replication;"
kubectl -n default get networkpolicy cnpg-default -o yaml
# Confirm the live NetworkPolicy still has the old inner-port-paired #1823
# shape before narrowing it in Step 2: the Vikunja/bootstrap rule pairs
# `5432`+`15008` and the CNPG-self rule pairs `5432`/`8000`+`15008`.
kubectl -n default get networkpolicy cnpg-default -o json | jq -r '.spec.ingress[] | ([.from[]?.podSelector.matchLabels["cnpg.io/cluster"] // .from[]?.podSelector.matchLabels["app.kubernetes.io/name"] // .from[]?.ipBlock.cidr // "?"] | join("|")), ([.ports[].port] | sort | join(","))'
kubectl get authorizationpolicy -A -o json | jq -r '.items[] | [.metadata.namespace, .metadata.name, ([.status.conditions[]? | .type+"="+.status] | join(","))] | @tsv'
kubectl get pods -A -l istio.io/dataplane-mode=ambient -o wide
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=30m --tail=500 | grep -Ei 'allow policies exist|denied|error=' || true
kubectl -n default get pods -l cnpg.io/cluster=default -o custom-columns='NAME:.metadata.name,SA:.spec.serviceAccountName,AMBIENT:.metadata.labels.istio\.io/dataplane-mode'
kubectl -n default get all,pvc,pdb -l istio.io/dataplane-mode=ambient -o name
kubectl -n default get cluster default -o jsonpath='{.status.phase}{"\t"}{.status.readyInstances}{"\n"}'
kubectl -n cnpg-system logs deploy/cnpg-controller-manager --since=30m | tail -80
```
Expected observed callers, with evidence source per caller:
- `pg_stat_activity`: only `default-2` streaming replica and `default/vikunja` app idle connections; no unexpected DB clients.
- CNPG self peer checks: pod readiness/Cluster status (operator logs no status errors; peer isolation check uses 8000).
- unmeshed CNPG operator plaintext to `8000`: operator logs/Cluster conditions and absence of status errors; no operator `5432` client in `pg_stat_activity`.
- unmeshed Prometheus plaintext to `9187`: Prometheus query for the Postgres target `up == 1`; not visible in `pg_stat_activity`.
- link-local kubelet probes to `8000`: pod readiness/Cluster status; not visible in `pg_stat_activity`.
- Barman: plugin/operator logs and `ContinuousArchiving`/`LastBackupSucceeded` conditions.
If any unexpected caller appears, stop and report rather than adding a broad rule. Save the current `restartedAt` annotation value; it is expected to be the value committed in PR 3. Also confirm from the NetworkPolicy output above that the live manifest still has the old inner-port-paired #1823 shape (`5432,15008` on the Vikunja/bootstrap rule; `5432,8000,15008` on the CNPG-self rule) before narrowing it in Step 2.

- [ ] **Step 2: Narrow the CNPG NetworkPolicy to the target shape and remove the rollout-only `restartedAt` annotation from `cluster.default.yaml`**

Narrow `NetworkPolicy/cnpg-default` to the target shape (see Task 1's YAML and the design's Decision 5): change the same-namespace Vikunja/bootstrap rule ports from `5432,15008` to `15008` only, and the same-namespace `cnpg.io/cluster: default` rule ports from `5432,8000,15008` to `15008` only — inner `5432`/`8000` for meshed callers are enforced by the `cnpg-default-allow` AuthorizationPolicy principals, never paired with `15008`. Preserve the unmeshed rules unchanged: `monitoring` Prometheus → `9187`, `cnpg-system` operator → `8000`, and `ipBlock 169.254.7.127/32` → `8000`. Then delete only `kubectl.kubernetes.io/restartedAt` from the CNPG Cluster `metadata.annotations`; preserve `argocd.argoproj.io/sync-options: Prune=confirm` and all other fields. Validate and commit:
```bash
test "$(yq ea 'select(.kind=="NetworkPolicy" and .metadata.name=="cnpg-default") | [.spec.ingress[] | select(.from[]?.podSelector.matchLabels["cnpg.io/cluster"] == "default") | .ports[].port] | join(",")' cluster.default.yaml)" = "15008"
test "$(yq ea 'select(.kind=="NetworkPolicy" and .metadata.name=="cnpg-default") | [.spec.ingress[] | select(.from[]?.podSelector.matchLabels["app.kubernetes.io/name"] == "vikunja") | .ports[].port] | join(",")' cluster.default.yaml)" = "15008"
test "$(yq ea 'select(.kind=="NetworkPolicy" and .metadata.name=="cnpg-default") | .spec.ingress[] | select(.from[]?.ipBlock.cidr != null) | .ports[].port' cluster.default.yaml)" = "8000"
yq ea 'select(.kind=="Cluster" and .metadata.name=="default") | [.metadata.annotations["argocd.argoproj.io/sync-options"], (.metadata.annotations["kubectl.kubernetes.io/restartedAt"] // "")] | @tsv' cluster.default.yaml | tail -n1
test -z "$(yq ea 'select(.kind=="Cluster" and .metadata.name=="default") | .metadata.annotations["kubectl.kubernetes.io/restartedAt"] // ""' cluster.default.yaml | tail -n1)"
git add cluster.default.yaml
git diff --cached --check
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git commit -m "chore(istio): align CNPG NetworkPolicy and remove rollout restart annotation"
```
Expected: meshed-peer NetworkPolicy rules carry only `15008` (no inner-port + `15008` pairing); unmeshed operator/Prometheus/link-local rules preserved; `argocd.argoproj.io/sync-options` remains `Prune=confirm`; `restartedAt` absent; validators pass; staged diff clean. (The single commit covers both the NetworkPolicy alignment and the annotation removal.)

- [ ] **Step 3: Update `docs/istio-ambient-runbook.md`**

Add a CNPG section covering:
- enrolled workloads/identities (`default-1`/`default-2` SA `cnpg-default`, bootstrap Job SA `vikunja`, labels, no namespace enrollment, no operator/Prometheus enrollment);
- policies/tables: `NetworkPolicy/cnpg-default` rules in the narrowed target shape (outer `15008` only for meshed peers; inner ports only for the unmeshed operator/Prometheus/link-local selectors); `AuthorizationPolicy/cnpg-default-allow` exact rules and the plaintext `ipBlocks` explanation for ports `8000`/`9187`; existing policies unchanged (including the mesh-wide `allow-nothing` default deny and `envoy-allow-all`);
- policy-pattern/Calico/enrollment-state notes: how the CNPG policies follow the runbook "NetworkPolicy and AuthorizationPolicy pattern" (AuthorizationPolicy as the only access policy on the meshed CNPG pods; the transitional NetworkPolicy exists only to narrow the unmeshed operator status `8000` and Prometheus scrape `9187` `ipBlock` callers, with outer `15008` for meshed peers and link-local probes); Calico sees only outer `15008` for HBONE and cannot enforce inner ports/identities (record the denying layer); `workloadSourceSpoofing` stays Disabled unless RPF drops are observed (then the `FelixConfiguration/default` gate + narrow `192.168.224.0/20` annotation together plus an admission follow-up); enrollment is pod-level today with the runbook's namespace target deferred until every pod in the namespace has an ALLOW policy;
- observed traffic matrix including Vikunja→`5432`, bootstrap Job→`5432`, CNPG self→`5432,8000`, operator→`8000`, Prometheus→`9187`, link-local probes→`8000`, S3 egress unmeshed; audit conclusion (no additional policy);
- validation commands for CNPG HBONE/identity, replication, operator status, Prometheus, Barman backup, negative probes, and policy status;
- rollback order: PR 3 -> partially revert PR 1 (PR 2 permanent due `serviceAccountName` immutability; keep `ServiceAccount/cnpg-default` in Git after PR 2; RoleBinding migration explanation); complete label removal and rollout so all CNPG pods are unmeshed before removing the ALLOW policy—under mesh-wide default-deny (`istio-system/allow-nothing`), removing the sole ALLOW policy while enrolled denies captured inbound traffic (fail-closed), not default-allow (removing `allow-nothing` itself restores default-allow); label deletion requires a new rolling restart, and PR 3 rollback after PR 4 must re-add a temporary new `restartedAt` value then remove it;
- operational notes: switchover on rollout (CNPG waits for an active streaming replica before promoting; never delete primary while no ready streaming replica exists), CNPG RoleBinding bug (#11332), label-patch-before-recreation breakage window plus rollback-first wedge intervention, rollout-only `restartedAt` annotation removed after verification (removal does not trigger a rollout; CNPG checks it only when present on the Cluster), no egress restriction, no real secrets, inherited-label objects/future-Job caveat, Prometheus selector breadth (repo `/name: prometheus` matches both Prometheus pods; only prom-kp selects the Postgres PodMonitor), weknora remains unmeshed with a different policy model.

- [ ] **Step 4: Validate docs, commit, push, open PR 4**

```bash
git diff --check
git add docs/istio-ambient-runbook.md
git commit -m "docs(istio): record CNPG ambient enrollment and audit"
git push -u origin chore/istio-cnpg-cleanup
gh pr create --base main --head chore/istio-cnpg-cleanup --title "chore(istio): finish CNPG ambient cleanup and audit" --body "Narrows NetworkPolicy/cnpg-default to the current runbook pattern (outer 15008 only for meshed sources; unmeshed operator/Prometheus/link-local rules preserved), removes the rollout-only kubectl.kubernetes.io/restartedAt annotation after PR 3 (no pod recreation expected), and records the default CNPG ambient enrollment, NetworkPolicy/AuthorizationPolicy, observed traffic matrix, validation, rollback, and the immutable SA migration. Spec: docs/superpowers/specs/2026-12-21-istio-cnpg-default-design.md"
```

- [ ] **Step 5: Post-merge verification of cleanup and runbook**

Wait for ArgoCD root Synced/Healthy, then verify removal did **not** trigger a CNPG rollout:
```bash
kubectl -n default get cluster default -o jsonpath='{.metadata.annotations.kubectl\.kubernetes\.io/restartedAt}{"\n"}'
kubectl -n default get pods -l cnpg.io/cluster=default -o json | jq -r '.items[] | [.metadata.name,.metadata.uid,.metadata.creationTimestamp] | @tsv' | sort > /tmp/cnpg-pods-after-pr4.txt
diff -u /tmp/cnpg-pods-before-pr4.txt /tmp/cnpg-pods-after-pr4.txt
kubectl -n default get cluster default -o jsonpath='{.status.phase}{"\t"}{.status.readyInstances}{"\n"}'
primary=$(kubectl -n default get cluster default -o jsonpath='{.status.currentPrimary}')
kubectl -n default exec "$primary" -c postgres -- psql -U postgres -d postgres -Atc "select client_addr, application_name, state from pg_stat_replication;"
```
Expected: Cluster `restartedAt` annotation empty/absent; the live `NetworkPolicy/cnpg-default` now matches the target shape (meshed-peer rules `15008` only; `9187`, operator `8000`, and link-local `8000` rules preserved; verified with the Step 2 `yq` assertions against `kubectl -n default get networkpolicy cnpg-default -o yaml`); pod name/UID/creationTimestamp diff empty (no pod recreated); Cluster healthy/readyInstances 2; replication active; Vikunja HTTP checks (`/api/v1/projects` 200 with client cert, certless 403 `UAEX`), Prometheus target up, Barman conditions/archiving healthy, operator logs no errors; post-narrowing flows verified — Vikunja/bootstrap HBONE `5432`, CNPG self replication/peer isolation, operator status, Prometheus scrape, and kubelet probes all work, with any denial recorded at its actual layer (ztunnel policy log vs Calico). Confirm runbook on `origin/main`, no unexpected callers, expected policies/workloads only. If any pod was recreated on annotation removal or a flow broke after the NetworkPolicy narrowing, stop and investigate before declaring success (do not re-add inner-port pairings).

**Completion gate:** PR 4 merged; NetworkPolicy narrowed to the target shape with all flows verified; rollout annotation removed with no pod recreation; runbook updated; audit shows only expected traffic/policies; no open follow-ups unless reported explicitly.
