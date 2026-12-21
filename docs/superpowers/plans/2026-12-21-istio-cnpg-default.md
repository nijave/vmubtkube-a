# Enroll the default CloudNativePG cluster in Istio ambient Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Migrate CNPG `default` to a dedicated ServiceAccount, enroll its two instance pods and the Vikunja bootstrap Job in Istio ambient mode, and enforce L4 allowlists for Postgres, CNPG self-traffic, operator status, and Prometheus metrics without modifying the CNPG operator or monitoring stack.

**Architecture:** Pre-stage a dedicated ServiceAccount, source-specific Calico NetworkPolicy, an inert Istio ALLOW AuthorizationPolicy, and bootstrap-Job enrollment while CNPG is unmeshed; migrate CNPG ServiceAccount and its operator-generated RoleBindings; then add pod-level ambient metadata and trigger one controlled CNPG rolling restart. Keep CNPG operator and Prometheus unmeshed; use explicit pod-CIDR `source.ipBlocks` rules only for their plaintext status/metrics ports and keep `5432` principal-only.

**Tech Stack:** Istio 1.32.2 ambient (ztunnel, AuthorizationPolicy), CloudNativePG 1.31.0, Kubernetes 1.37.3, Calico NetworkPolicy, ArgoCD, Helm, kubeconform, pluto, promtool.

**Spec:** `docs/superpowers/specs/2026-12-21-istio-cnpg-default-design.md`

## Global Constraints

- **One PR per task.** Branch each task from current `origin/main`; open its PR, and do not start the next task until the previous PR is merged, ArgoCD-synced, and live verification passes. Never combine phases in one PR.
- **Git hygiene:** preserve unrelated working-tree changes; use an isolated worktree/branch; stage explicit paths only; never use blanket `git add`; never push to `main`.
- **Scope:** enroll only CNPG pods `default-1`/`default-2` and the Vikunja bootstrap Job; do not label namespace `default` or enroll `cnpg-controller-manager`, `barman-cloud`, `prometheus-*`, or other CNPG clusters. No waypoints, Gateway API, sidecars, or `PeerAuthentication`.
- **Identities:** Vikunja Deployment and bootstrap Job `cluster.local/ns/default/sa/vikunja`; CNPG `cluster.local/ns/default/sa/cnpg-default`; operator stays unmeshed. Existing Envoy/authz/Vikunja policies must not change.
- **CNPG ServiceAccount migration is permanent:** `spec.serviceAccountName` is immutable once set (absent -> `cnpg-default` is allowed; unsetting it requires recreating the Cluster). CNPG 1.31 `createRoleBinding` ignores `AlreadyExists` and will not update existing subjects (upstream #11332); pre-add the new SA subject to `RoleBinding/default` and `RoleBinding/default-barman-cloud`, then remove the old `default` subject after verification. Never revert `serviceAccountName`; rollback only PR 3 and (if needed) PR 1.
- **NetworkPolicy:** only source-specific ingress rules; no from-less rule/open `15008`, no egress rules. Sources: same-namespace Vikunja app labels and `app.kubernetes.io/component=vikunja-bootstrap` -> `5432,15008`; same-namespace `cnpg.io/cluster=default` -> `5432,8000,15008`; `monitoring` Prometheus `app.kubernetes.io/name=prometheus` -> `9187`; `cnpg-system` `app.kubernetes.io/name=cloudnative-pg` -> `8000`; `ipBlock 169.254.7.127/32` -> `8000`.
- **AuthorizationPolicy:** `default/cnpg-default-allow` selects `cnpg.io/cluster: default`, ALLOW, exact rules: principal `cluster.local/ns/default/sa/vikunja` -> `5432`; principal `cluster.local/ns/default/sa/cnpg-default` -> `5432,8000`; `source.ipBlocks: 192.168.224.0/20` -> `8000,9187` (unmeshed operator/Prometheus; plaintext cannot match principals in ambient). Port `5432` must have no ipBlock rule. Do not add from-less rules.
- **Bootstrap Job:** pod template labels `app.kubernetes.io/component: vikunja-bootstrap` and `istio.io/dataplane-mode: ambient`; `serviceAccountName: vikunja`; `automountServiceAccountToken: false`. Existing script, SQL role, and `SSLMODE: disable` stay unchanged.
- **CNPG rollout:** changing `spec.inheritedMetadata.labels` patches pod labels in place; trigger recreation with a committed `metadata.annotations.kubectl.kubernetes.io/restartedAt` value in PR 3. Expect replica(s) rolled first, primary last; existing `primaryUpdateMethod: restart` causes a brief primary outage. Take a fresh backup/announce maintenance before PR 2 and PR 3.
- **Probe safety:** use the Job-owned helper from the `Temporary probe Job helper` section of `docs/superpowers/plans/2026-12-20-istio-ambient.md` (never bare Pods); never-true readinessGates, `automountServiceAccountToken: false`, bounded deadline, explicit cleanup. Probes reusing Vikunja/CNPG labels must be not-Ready so they never enter Service endpoints. Never print real certs, keys, tokens, or Secret values.
- **Validation gates:** stage explicit files before running validators. Run `sh .ci/validate.sh`, `sh .ci/validate-pluto.sh`, and `.ci/validate-prom-rules.sh` where relevant; run `.ci/validate-helm.sh` for `application.vikunja.yaml` changes (CI is authoritative; local Helm 3.14.3 has a known pre-existing failure on untouched `immich/application.immich.yaml`, so use `SKIP=helm-validate` only for that pre-existing local failure). Capture actual command output in PR descriptions. Inspect all pods/nodes, not samples; record ztunnel workload/identity/denial evidence, not just HTTP statuses.
- **No real secrets:** obtain client cert paths via `mktemp -d` chmod 700 from `homelab-pki/pki-nick-desktop`, clean up afterward; never echo secret material.

## Review Focus

1. **CNPG Shared ServiceAccount / RoleBinding migration fails closed or leaves default SA privileged:** CNPG's `createRoleBinding` bug leaves `default` subject bound and denies the new SA API access. Pinned in Task 2 by pre-add verification before merge, rollout SA/RBAC checks, `kubectl auth can-i` for both SAs, live secret reads, and cleanup assertions.
2. **Authz ALLOW policy denies plaintext operator/Prometheus or opens DB port to plaintext:** ambient rejects non-mesh plaintext when only principals are used on `5432`, while an ipBlock on `5432` would let any PodCIDR plaintext through if NetworkPolicy drifted. Pinned in Task 1/3 by exact rule assertions, operator status/Prometheus `up`, and negative plaintext/HBONE wrong-SA `5432` probes.
3. **CNPG NetworkPolicy misses 15008, peer port 8000, or link-local probes:** replication, peer isolation checks, or kubelet probes fail, or `15008` is opened broadly. Pinned in Task 1/3 by exact NetworkPolicy assertions, pod readiness/Cluster Ready state, active streaming replication, and all-pod checks.
4. **CNPG rollback or rolling update leaves mixed plaintext/HBONE state:** `inheritedMetadata` patching before pod recreation and `serviceAccountName` immutability can leave an old SA/RBAC or half-enrolled pods. Pinned in Task 2/3 by pod recreation/SA checks, old-pod absence, ztunnel HBONE dump for both pods, and replica/primary restart tests; rollback instructions keep the SA and unenroll only ambient labels/policies.
5. **Barman/backup or bootstrap hook breaks under HBONE:** plugin sidecar loses SA permissions, S3 egress or bootstrap Job hook fails, or hook Pod has wrong identity. Pinned in Task 1 by SA/label assertions and live hook Job, and in Task 3 by Barman WAL-archive logs/conditions, backup status, and hook/probe connectivity.

---

### Task 1: Pre-stage CNPG identity, NetworkPolicy, AuthorizationPolicy, and enroll bootstrap Job (PR 1)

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
kubectl get pods -A -l istio.io/dataplane-mode=ambient -o wide
kubectl get authorizationpolicy -A -o json | jq -r '.items[] | [.metadata.namespace, .metadata.name] | @tsv'
```
Expected: only `default-2` streaming replication and `vikunja` DB connections; CNPG pods use SA `default` and have no ambient label; `cnpg-default` SA does not exist; ambient pods are only the prior 8 (Envoy/authz/Vikunja; ignore any unrelated newly deployed workloads). Save `client_addr` baseline in the PR description.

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
# CNPG instance pods need both plaintext ports (current) and 15008 (after
# ambient enrollment). Keep 15008 attached to source-specific selectors; no
# from-less rules and no egress restriction. The operator uses only status
# port 8000; Prometheus scrapes metrics 9187; kubelet probes are SNAT'd to
# 169.254.7.127 and bypass Istio policy enforcement but still need this rule.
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
          port: 5432
        - protocol: TCP
          port: 15008
    - from:
        - podSelector:
            matchLabels:
              cnpg.io/cluster: default
      ports:
        - protocol: TCP
          port: 5432
        - protocol: TCP
          port: 8000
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

In `application.vikunja.yaml`, update the `additionalObjects` bootstrap Job template only: add pod template labels and SA settings, and update the surrounding comment that says it stays non-ambient. The Job spec section becomes:

```yaml
            spec:
              backoffLimit: 6
              ttlSecondsAfterFinished: 86400
              template:
                metadata:
                  labels:
                    app.kubernetes.io/component: vikunja-bootstrap
                    istio.io/dataplane-mode: ambient
                spec:
                  automountServiceAccountToken: false
                  serviceAccountName: vikunja
                  restartPolicy: OnFailure
```

Do not alter the Job's containers, env, script, volumes, or hook annotations. Update the top comment in the vikunja values to say the bootstrap hook Job now enrolls with SA `vikunja` and the `app.kubernetes.io/component: vikunja-bootstrap` label.

- [ ] **Step 5: Assert manifests and validate**
```bash
yq ea 'select(.kind=="ServiceAccount" and .metadata.name=="cnpg-default") | [.automountServiceAccountToken, .metadata.namespace] | @tsv' cluster.default.yaml
yq ea 'select(.kind=="NetworkPolicy" and .metadata.name=="cnpg-default") | .spec | @json' cluster.default.yaml
yq ea 'select(.kind=="AuthorizationPolicy" and .metadata.name=="cnpg-default-allow") | .spec | @json' istio-authorizationpolicy-cnpg-default.yaml
yq '.spec.source.helm.valuesObject.vikunja.additionalObjects[] | select(.kind=="Job") | .spec.template.metadata.labels' application.vikunja.yaml
yq '.spec.source.helm.valuesObject.vikunja.additionalObjects[] | select(.kind=="Job") | [.spec.template.spec.serviceAccountName, .spec.template.spec.automountServiceAccountToken] | @tsv' application.vikunja.yaml
test "$(yq ea '[select(.kind=="NetworkPolicy") | .spec.ingress[] | select(has("from")|not)] | length' cluster.default.yaml)" -eq 0
sh .ci/validate.sh
sh .ci/validate-pluto.sh
# For the Helm values change, run validate-helm. Local Helm 3.14.3 has a known
# pre-existing failure only on untouched immich/application.immich.yaml; if that
# is the only failure, record the output and rely on CI validate-helm.
sh .ci/validate-helm.sh
```
Expected: SA `false default`; NetworkPolicy has all source-specific rules and no from-less rule; AuthorizationPolicy exact 3 rules and 2 principals; Job labels include both ambient and bootstrap component; Job SA `vikunja`, automount `false`; validate.sh and validate-pluto exit 0; validate-helm passes, or its only failure is the pre-existing immich/Helm 3.14.3 case (record actual output and use `SKIP=helm-validate` for the local commit hook in that case).

- [ ] **Step 6: Commit, push, open PR 1**

```bash
git add cluster.default.yaml istio-authorizationpolicy-cnpg-default.yaml application.vikunja.yaml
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
Also verify Vikunja HTTP via client certificate (extract public client cert/key to a temporary `mktemp -d` chmod 700, never print content): `/api/v1/projects` returns 200; certless returns 403 with `x-envoy-response-flags: UAEX`; Prometheus target for `default` Postgres is up; Barman WAL archive logs have no new errors; CNPG pods still use SA `default` and have no ambient label; the pre-staged AuthorizationPolicy is present/accepted and inert (CNPG unmeshed). Run one Job-owned negative probe using the previous plan's helper:
- non-ambient Job with no matching CNPG NetworkPolicy labels attempting TCP `default-rw.default.svc.cluster.local:5432` (`registry.apps.nickv.me/library/busybox:1.38.0`, `nc -w 5 default-rw.default.svc.cluster.local 5432`); expected failed/timeout due NetworkPolicy; inspect Calico/ztunnel logs; delete the Job afterward.
- Re-run the `pg_stat_activity` query and save actual observed callers for PR 2/4. Report any unexpected caller and stop.

- [ ] **Step 8: Rollback (only if needed before PR 3)**
Revert PR 1 via Git; delete the CNPG NetworkPolicy/AuthorizationPolicy via sync; confirm bootstrap Job returns to its prior non-ambient default-SA spec; CNPG remains unmeshed on its existing SA. Do not touch PR 2 once applied.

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
```
Expected: SA exists; cluster has no `serviceAccountName` yet.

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
Expected: server dry-run prints `cluster.postgresql.cnpg.io/default` (only warning about no sync replication); yq `cnpg-default`; validators pass; diff clean.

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
Expected: both RoleBindings list only `ServiceAccount:default/cnpg-default`; `can-i` returns `yes` for `cnpg-default` and `no` for `default` on both secrets. Recheck app/replication/metrics and Barman archive after cleanup; record results in PR 2.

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
```
Expected: both pods SA `cnpg-default`, no ambient label; policy accepted or present; cluster healthy. Confirm a recent backup/WAL archive before changing pods; record current primary.

- [ ] **Step 2: Edit `cluster.default.yaml`**

Add to Cluster `metadata.annotations`:
```yaml
  annotations:
    argocd.argoproj.io/sync-options: Prune=confirm
    kubectl.kubernetes.io/restartedAt: "2026-12-21T06:00:00Z"
```
(Use the actual UTC timestamp at PR creation; any unique value that differs from the existing pod annotation triggers the CNPG rolling restart.) Add under Cluster `spec`:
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
Expected: timestamp non-empty; label `ambient`; SA `cnpg-default`; NetworkPolicy ports include `5432,8000,9187,15008`; authz rules length 3; validators pass.

- [ ] **Step 4: Commit, push, open PR 3**

```bash
git add cluster.default.yaml
git commit -m "feat(istio): enroll default CNPG cluster in ambient mode"
git push -u origin feat/istio-cnpg-ambient
gh pr create --base main --head feat/istio-cnpg-ambient --title "feat(istio): enroll default CNPG cluster in ambient mode" --body "Adds inheritedMetadata ambient label and restartedAt rollout trigger to default CNPG cluster; uses pre-staged SA, NetworkPolicy, and AuthorizationPolicy from PR 1 and dedicated SA from PR 2. Spec: docs/superpowers/specs/2026-12-21-istio-cnpg-default-design.md"
```

- [ ] **Step 5: Post-merge rollout and positive verification**

Wait for ArgoCD root Synced/Healthy and CNPG rolling update to finish (replicas first, primary last; expect brief primary restart). Run:

```bash
kubectl -n default get pods -l cnpg.io/cluster=default -o wide --show-labels
kubectl -n default get pods -l cnpg.io/cluster=default -o custom-columns='NAME:.metadata.name,SA:.spec.serviceAccountName,AMBIENT:.metadata.labels.istio\.io/dataplane-mode,READY:.status.containerStatuses[*].ready,CREATED:.metadata.creationTimestamp'
kubectl -n default get cluster default -o jsonpath='{.status.phase}{"\t"}{.status.readyInstances}{"\t"}{.status.currentPrimary}{"\n"}'
kubectl -n default get authorizationpolicy cnpg-default-allow -o yaml | yq '.spec, .status.conditions'
kubectl -n default exec default-1 -c postgres -- psql -U postgres -d postgres -Atc "select client_addr, application_name, state, sync_state from pg_stat_replication;"
kubectl -n default exec default-1 -c postgres -- psql -U postgres -d postgres -Atc "select slot_name, active, plugin from pg_replication_slots;"
kubectl -n cnpg-system logs deploy/cnpg-controller-manager --since=15m | tail -80
kubectl -n default logs -l cnpg.io/cluster=default --all-containers --since=15m --tail=80 | grep -Ei 'error|fail|denied|archive' || true
```
Inspect ztunnel config dump without printing certificates:
```bash
zpod=$(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
kubectl -n istio-system port-forward pod/$zpod 15000:15000 >/tmp/zt-cnpg-pf.log 2>&1 &
ztpid=$!
sleep 1
curl -s http://127.0.0.1:15000/config_dump | jq -r '.workloads[] | select(.namespace=="default" and (.name=="default-1" or .name=="default-2")) | [.namespace,.name,.serviceAccount,.protocol] | @tsv'
kill $ztpid
```
Expected: both CNPG pods have SA `cnpg-default`, `ambient` label, Ready; ztunnel shows both `HBONE` with `serviceAccount=cnpg-default`; Cluster Ready/healthy/readyInstances 2; replication active (`streaming`); policy `ZtunnelAccepted=True`; operator logs no status errors; Barman/plugin logs show successful WAL archive/backup; Vikunja `/api/v1/info`, `/api/v1/projects`, `/api/v1/user` return 200 with client cert and certless returns 403 `UAEX`; Prometheus query for Postgres target `up == 1` (use port-forward on `prom-kp-prometheus`); all other ambient pods remain healthy. Vikunja app HTTP checks exercise the positive `default/sa/vikunja` → `5432` HBONE path; also confirm the bootstrap hook Job still completes if a subsequent ArgoCD sync runs it. Do not print secret values.

- [ ] **Step 6: Negative probes and replication/failover checks**

Use the Job-owned helper from `docs/superpowers/plans/2026-12-20-istio-ambient.md`, with `automountServiceAccountToken: false`, never-true readinessGate, bounded deadline, cleanup. Use `busybox:1.38.0` (`registry.apps.nickv.me/library/busybox:1.38.0`) with `nc -w 5 default-rw.default.svc.cluster.local 5432`:
1. Plaintext source with allowed NetworkPolicy labels but no ambient label:
   `NAME=cnpg-deny-plaintext-vikunja`, namespace `default`, labels `app.kubernetes.io/name=vikunja,app.kubernetes.io/instance=vikunja`, SA `default`. Expected: fails/connection reset; ztunnel deny log shows policy rejection and no identity on `:5432`.
2. HBONE wrong identity with allowed labels:
   `NAME=cnpg-deny-hbone-defaultsa`, namespace `default`, labels `istio.io/dataplane-mode=ambient,app.kubernetes.io/name=vikunja,app.kubernetes.io/instance=vikunja`, SA `default`. Expected: fails; ztunnel deny log shows source identity `spiffe://cluster.local/ns/default/sa/default` rejected on `:5432` (principal mismatch), proving HBONE identity required.
3. Reference positive probe: Job with labels `istio.io/dataplane-mode=ambient,app.kubernetes.io/name=vikunja,app.kubernetes.io/instance=vikunja`, SA `vikunja`, same command succeeds at TCP connect/psql (if using `nc`, allow timeout after connect); verify allowed path works with correct principal.
Check probe Jobs are deleted afterward and production pods/Service endpoints unchanged. Also check ztunnel logs across all ztunnel pods (`kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=15m --tail=300 | grep -Ei 'allow policies exist|denied|error=|hbone'`) and record actual evidence.

Replication/rejoin test:
```bash
replica=$(kubectl -n default get pods -l cnpg.io/cluster=default -o json | jq -r --arg p "$(kubectl -n default get cluster default -o jsonpath='{.status.currentPrimary}')" '.items[] | select(.metadata.name != $p) | .metadata.name)
kubectl -n default delete pod "$replica"
# wait for recreated replica to be Ready and replication active; inspect its SA/label and ztunnel HBONE
kubectl -n default get pods -l cnpg.io/cluster=default -o wide
kubectl -n default exec default-1 -c postgres -- psql -U postgres -d postgres -Atc "select client_addr, application_name, state from pg_stat_replication;"
```
Expected: replica returns Ready with `cnpg-default`/ambient label, ztunnel shows HBONE, replication resumes. For a planned failover check in a maintenance window, delete the primary pod after a fresh backup, wait for promotion/rejoin and app reconnection, and verify both pods again; record outcome. If any probe/failover fails, do not broaden policies: collect ztunnel/Calico/CNPG logs and stop.

- [ ] **Step 7: Rollback for PR 3**
CNPG does not remove labels from existing pods when `spec.inheritedMetadata` labels are deleted. Do not rely on a plain git revert alone: remove the ambient `inheritedMetadata` label and change `metadata.annotations.kubectl.kubernetes.io/restartedAt` to a new unique timestamp (or otherwise trigger a rolling update) so CNPG recreates pods without the ambient label; wait for old pods to disappear and verify new pods are non-ambient with SA `cnpg-default`. Keep PR 2 (and PR 1 unless rolling back PR 1); after rollback verify app/replication/backup/metrics. Never remove `serviceAccountName: cnpg-default`.

**Completion gate:** PR 3 merged; both CNPG pods HBONE with `cnpg-default`; policy attached; app/replication/backup/metrics/operator/probes verified; no probe Jobs left; all pods/nodes checked.

---

### Task 4: Audit live traffic and update runbook (PR 4)

**Files:**
- Modify: `docs/istio-ambient-runbook.md`

**Interfaces:**
- Consumes: live CNPG enrollment and policy state from PR 1–PR 3.
- Produces: documented CNPG enrollment, policy table, observed traffic matrix, validation/rollback notes; no manifest changes unless the audit finds an unexpected caller (then stop and amend the design instead).

- [ ] **Step 1: Create branch from latest `origin/main` and run stack audit**

```bash
git fetch origin
git switch -c docs/istio-cnpg-audit origin/main
kubectl -n default exec default-1 -c postgres -- psql -U postgres -d postgres -Atc "select coalesce(client_addr::text,'local'), usename, datname, state, application_name from pg_stat_activity where client_addr is not null order by 1,2,3;"
kubectl -n default exec default-1 -c postgres -- psql -U postgres -d postgres -Atc "select client_addr, application_name, state, sync_state from pg_stat_replication;"
kubectl -n default get networkpolicy cnpg-default -o yaml
kubectl get authorizationpolicy -A -o json | jq -r '.items[] | [.metadata.namespace, .metadata.name] | @tsv'
kubectl get pods -A -l istio.io/dataplane-mode=ambient -o wide
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=30m --tail=500 | grep -Ei 'allow policies exist|denied|error=' || true
kubectl -n default get pods -l cnpg.io/cluster=default -o custom-columns='NAME:.metadata.name,SA:.spec.serviceAccountName,AMBIENT:.metadata.labels.istio\.io/dataplane-mode'
```
Expected observed callers: `default-2` streaming replica; `default/vikunja` app; CNPG pods to peer `8000`; unmeshed CNPG operator plaintext to `8000`; unmeshed Prometheus plaintext to `9187`; link-local kubelet probes to `8000`; no unexpected DB clients. If any unexpected caller appears, stop and report rather than adding a broad rule.

- [ ] **Step 2: Update `docs/istio-ambient-runbook.md`**

Add a CNPG section covering:
- enrolled workloads/identities (`default-1`/`default-2` SA `cnpg-default`, bootstrap Job SA `vikunja`, labels, no namespace enrollment, no operator/Prometheus enrollment);
- policies/tables: `NetworkPolicy/cnpg-default` rules; `AuthorizationPolicy/cnpg-default-allow` exact rules and the plaintext `ipBlocks` explanation for ports `8000`/`9187`; existing two policies unchanged;
- observed traffic matrix including Vikunja→`5432`, bootstrap Job→`5432`, CNPG self→`5432,8000`, operator→`8000`, Prometheus→`9187`, link-local probes→`8000`, S3 egress unmeshed; audit conclusion (no additional policy);
- validation commands for CNPG HBONE/identity, replication, operator status, Prometheus, Barman backup, negative probes, and policy status;
- rollback order: PR 3 -> PR 1 (PR 2 permanent due `serviceAccountName` immutability; RoleBinding migration explanation); warning that removing sole ALLOW returns default-allow;
- operational notes: primary restart on rollout, CNPG RoleBinding bug (#11332), mixed-label window, `restartedAt`, no egress restriction, no real secrets.

- [ ] **Step 3: Validate, commit, open PR 4, post-merge verify**

```bash
git diff --check
git add docs/istio-ambient-runbook.md
git commit -m "docs(istio): record CNPG ambient enrollment and audit"
git push -u origin docs/istio-cnpg-audit
gh pr create --base main --head docs/istio-cnpg-audit --title "docs(istio): record CNPG ambient enrollment and audit" --body "Records the default CNPG cluster ambient enrollment, NetworkPolicy/AuthorizationPolicy, observed traffic matrix, validation, and rollback (including the immutable SA migration). Spec: docs/superpowers/specs/2026-12-21-istio-cnpg-default-design.md"
```
After merge, confirm runbook on `origin/main`, no unexpected callers, and still only the expected policies/workloads.

**Completion gate:** PR 4 merged; runbook updated; audit shows only expected traffic/policies; no open follow-ups unless reported explicitly.
