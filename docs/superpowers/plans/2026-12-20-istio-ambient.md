# Istio Ambient Deployment and Staged Enrollment Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Deploy Istio 1.32.2 in ambient mode via ArgoCD Helm applications with nothing enrolled, then in separate PRs enroll Contour's Envoy and `python-envoy-authz`, enroll Vikunja, and enforce L4 mTLS identity allowlists for `python-envoy-authz` and Vikunja.

**Architecture:** Four ArgoCD Helm-source Applications (`base`, `istiod` with `profile=ambient`, `cni` with `profile=ambient`, `ztunnel`) in `istio-system`; pod-level ambient labels on selected pods only; dedicated ServiceAccounts for source identities; NetworkPolicy HBONE/probe allowances; Istio `AuthorizationPolicy` ALLOW rules with principals and workload ports.

**Tech Stack:** ArgoCD Helm-source Applications, Istio 1.32.2 ambient, Kubernetes manifests, Calico NetworkPolicy/FelixConfiguration, kubeconform, pluto, Renovate, Contour/Envoy, python-envoy-authz, Vikunja chart.

**Spec:** `docs/superpowers/specs/2026-12-20-istio-ambient-design.md`

## Global Constraints

- **One PR per task.** Each task runs on its own branch based on the latest `origin/main`; open its PR, and do not start the next task until the previous PR is merged, synced by ArgoCD, and its live verification passes. Never combine two phases in one PR.
- **Git hygiene:** preserve unrelated working-tree changes (`dependabot-status.sh` may show as `AD` in other checkouts); use an isolated worktree/branch if needed; stage explicit paths only; never use blanket `git add`; never push to `main`.
- **Chart source/version:** `repoURL: https://blob.istio.io/istio-release/charts`, `targetRevision: 1.32.2` for all four charts. Release names: `istio-base`, `istiod`, `istio-cni`, `ztunnel`. Namespace: `istio-system`. Base application has automated prune disabled.
- **Cluster facts:** Kubernetes 1.37.3; Calico 3.33.1 iptables (`bpfEnabled: false`, `nftablesMode: Disabled`); Calico CNI config file `10-calico.conflist`, `binDir /opt/cni/bin`, `confDir /etc/cni/net.d`. Add FelixConfiguration `workloadSourceSpoofing: Any` for Calico in Task 1.
- **Resource values (exact):** istiod `profile: ambient`, `autoscaleEnabled: false`, `replicaCount: 2`, requests `100m`/`256Mi`, limits `1000m`/`1Gi`; istio-cni `profile: ambient`, `cniConfFileName: 10-calico.conflist`, requests `50m`/`64Mi`, limits `200m`/`256Mi`; ztunnel requests `50m`/`128Mi`, limits `500m`/`512Mi`.
- **Enrollment scope:** pod-level label `istio.io/dataplane-mode: ambient` only, on: Envoy DaemonSet pods, `python-envoy-authz` Deployment pods, Vikunja Deployment pods. Do not label namespaces; do not enroll the Contour controller, OTel collectors, CNPG Postgres, or the Vikunja bootstrap Job. No sidecars, Gateway API CRDs, waypoints, or `PeerAuthentication`.
- **Identity names:** Envoy `cluster.local/ns/projectcontour/sa/envoy`; authz `cluster.local/ns/projectcontour/sa/python-envoy-authz`; Vikunja `cluster.local/ns/default/sa/vikunja`. Policies use workload ports: Envoy→authz `5000`, Vikunja→authz `5001`, Envoy/authz→Vikunja `3456`.
- **NetworkPolicy ambient additions:** TCP `15008` ingress rule (no `from`) and ingress from `ipBlock 169.254.7.127/32` on `python-envoy-authz` and Vikunja. Keep existing 5000/5001 and 3456 rules. Cluster is IPv4 single-stack.
- **Validation:** new untracked files are invisible to `.ci/validate.sh`/`.ci/validate-pluto.sh` because they enumerate `git ls-files`; stage explicit paths (or `git add -N`) before running validators. Run `sh .ci/validate.sh`, and the Helm/pluto scripts where indicated below. Tests are manifest assertions plus live smoke/negative checks; paste actual command results in the PR description.
- **No real secrets:** do not print or commit client private keys, tokens, or Secret values while running smoke tests.

## Review Focus

1. **Base CRDs pruned or ordered before namespace/dependents:** an `istio-base` app with prune enabled, or missing sync-wave ordering, can delete or fail to apply Istio CRDs; pinned in Task 1 by `yq` assertions on `prune: false` and waves `-11/-10/-9/-8/-7`, CI render, and live CRD count.
2. **Calico CNI chain/RPF breaks networking or ambient HBONE:** istio-cni edits `10-calico.conflist` and Calico needs `workloadSourceSpoofing: Any`; pinned in Task 1 by Felix yq/live field and a new busybox pod DNS/HTTP smoke test, and in Task 2 by the certless `401` ext_authz HBONE check.
3. **NetworkPolicy misses TCP 15008 or link-local probe SNAT:** probes fail or ambient HBONE is blocked; pinned in Tasks 2 and 4 by `yq` assertions for `15008` and `169.254.7.127/32`, plus pod readiness/rollout and probe checks.
4. **ALLOW policy applied early or with a missing peer rule:** an incomplete ALLOW denies valid Vikunja/Contour traffic; pinned in Task 3 by asserting both Vikunja callers and the inert-before-enrollment check, and in Task 5 by asserting both peer/port rules atomically plus positive/negative live tests.
5. **Wrong ServiceAccount/label/principal or Service-vs-workload port:** policy silently fails open or denies the allowed caller; pinned in Tasks 2/4 by SA/label assertions, and in Task 5 by SA-specific allow/deny pod tests and cross-port denial checks.

---

### Task 1: Deploy Istio ambient control plane (PR 1)

**Files:**
- Create: `namespace.istio.yaml`
- Create: `application.istio-base.yaml`
- Create: `application.istiod.yaml`
- Create: `application.istio-cni.yaml`
- Create: `application.istio-ztunnel.yaml`
- Modify: `application.calico.yaml`
- Modify: `renovate.json`

**Interfaces:**
- Consumes: existing ArgoCD root app, `argocd` namespace, Calico 3.33.1 on all nodes, `application.external-secrets.yaml` Application syncPolicy shape.
- Produces: `Namespace/istio-system`; Istio CRDs including `security.istio.io/v1 AuthorizationPolicy`; child Applications `istio-base`, `istiod`, `istio-cni`, `ztunnel`; ztunnel/CNI ready on all 8 nodes; Felix source-spoofing setting. Later tasks consume the CRDs, node agents, and ztunnel.

- [ ] **Step 1: Create a clean implementation branch from current `origin/main`**

Run:
```bash
git fetch origin
git switch -c feat/istio-ambient origin/main
git branch --show-current
test -f docs/superpowers/specs/2026-12-20-istio-ambient-design.md
```
Expected: branch is `feat/istio-ambient`; the design doc exists (the docs PR must be merged first).

- [ ] **Step 2: Create `namespace.istio.yaml`**

```yaml
apiVersion: v1
kind: Namespace
metadata:
  annotations:
    argocd.argoproj.io/sync-wave: "-11"
  labels:
    kubernetes.io/metadata.name: istio-system
  name: istio-system
```

- [ ] **Step 3: Create `application.istio-base.yaml`**

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: istio-base
  namespace: argocd
  annotations:
    argocd.argoproj.io/sync-wave: "-10"
  finalizers:
    - resources-finalizer.argocd.argoproj.io
spec:
  project: default
  destination:
    server: "https://kubernetes.default.svc"
    namespace: istio-system
  syncPolicy:
    automated:
      prune: false
      selfHeal: true
    syncOptions:
    - PruneLast=true
    - ServerSideApply=true
    - RespectIgnoreDifferences=true
    retry:
      backoff:
        duration: 5s
        factor: 2
        maxDuration: 3m0s
      limit: 2
  source:
    chart: base
    repoURL: https://blob.istio.io/istio-release/charts
    targetRevision: 1.32.2
    helm:
      releaseName: istio-base
```

- [ ] **Step 4: Create `application.istiod.yaml`**

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: istiod
  namespace: argocd
  annotations:
    argocd.argoproj.io/sync-wave: "-9"
  finalizers:
    - resources-finalizer.argocd.argoproj.io
spec:
  project: default
  destination:
    server: "https://kubernetes.default.svc"
    namespace: istio-system
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
    - PruneLast=true
    - ServerSideApply=true
    - RespectIgnoreDifferences=true
    retry:
      backoff:
        duration: 5s
        factor: 2
        maxDuration: 3m0s
      limit: 2
  source:
    chart: istiod
    repoURL: https://blob.istio.io/istio-release/charts
    targetRevision: 1.32.2
    helm:
      releaseName: istiod
      valuesObject:
        profile: ambient
        autoscaleEnabled: false
        replicaCount: 2
        resources:
          requests:
            cpu: 100m
            memory: 256Mi
          limits:
            cpu: 1000m
            memory: 1Gi
```

- [ ] **Step 5: Create `application.istio-cni.yaml`**

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: istio-cni
  namespace: argocd
  annotations:
    argocd.argoproj.io/sync-wave: "-8"
  finalizers:
    - resources-finalizer.argocd.argoproj.io
spec:
  project: default
  destination:
    server: "https://kubernetes.default.svc"
    namespace: istio-system
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
    - PruneLast=true
    - ServerSideApply=true
    - RespectIgnoreDifferences=true
    retry:
      backoff:
        duration: 5s
        factor: 2
        maxDuration: 3m0s
      limit: 2
  source:
    chart: cni
    repoURL: https://blob.istio.io/istio-release/charts
    targetRevision: 1.32.2
    helm:
      releaseName: istio-cni
      valuesObject:
        profile: ambient
        cniConfFileName: 10-calico.conflist
        resources:
          requests:
            cpu: 50m
            memory: 64Mi
          limits:
            cpu: 200m
            memory: 256Mi
```

- [ ] **Step 6: Create `application.istio-ztunnel.yaml`**

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: ztunnel
  namespace: argocd
  annotations:
    argocd.argoproj.io/sync-wave: "-7"
  finalizers:
    - resources-finalizer.argocd.argoproj.io
spec:
  project: default
  destination:
    server: "https://kubernetes.default.svc"
    namespace: istio-system
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
    - PruneLast=true
    - ServerSideApply=true
    - RespectIgnoreDifferences=true
    retry:
      backoff:
        duration: 5s
        factor: 2
        maxDuration: 3m0s
      limit: 2
  source:
    chart: ztunnel
    repoURL: https://blob.istio.io/istio-release/charts
    targetRevision: 1.32.2
    helm:
      releaseName: ztunnel
      valuesObject:
        resources:
          requests:
            cpu: 50m
            memory: 128Mi
          limits:
            cpu: 500m
            memory: 512Mi
```

- [ ] **Step 7: Add Calico source spoofing to `application.calico.yaml`**

In the existing `FelixConfiguration/default` resource, add one line under `spec:` (after `prometheusMetricsPort: 9091`):
```yaml
  workloadSourceSpoofing: Any
```
Reason: Istio's CNI chart README requires this for Calico operator installs so ambient traffic can bypass RPF checks.

- [ ] **Step 8: Group Istio charts in `renovate.json`**

Add this object to the `packageRules` array (valid JSON; maintain trailing commas):
```json
    {
      "description": "Istio ambient charts — keep base/istiod/cni/ztunnel on the same version",
      "matchManagers": ["argocd"],
      "matchFileNames": [
        "application.istio-base.yaml",
        "application.istiod.yaml",
        "application.istio-cni.yaml",
        "application.istio-ztunnel.yaml"
      ],
      "groupName": "istio"
    }
```

- [ ] **Step 9: Stage explicit paths, validate manifests, and assert pinned policy values**

Run:
```bash
git add namespace.istio.yaml application.istio-base.yaml application.istiod.yaml application.istio-cni.yaml application.istio-ztunnel.yaml application.calico.yaml renovate.json
git diff --cached --stat
sh .ci/validate.sh
sh .ci/validate-helm.sh
sh .ci/validate-pluto.sh
jq empty renovate.json
test "$(yq -r '.spec.syncPolicy.automated.prune' application.istio-base.yaml)" = "false"
test "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"]' namespace.istio.yaml)" = "-11"
test "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"]' application.istio-base.yaml)" = "-10"
test "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"]' application.istiod.yaml)" = "-9"
test "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"]' application.istio-cni.yaml)" = "-8"
test "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"]' application.istio-ztunnel.yaml)" = "-7"
test "$(yq -r 'select(.kind == "FelixConfiguration") | .spec.workloadSourceSpoofing' application.calico.yaml)" = "Any"
jq -e '.packageRules[] | select(.groupName == "istio") | (.matchManagers == ["argocd"]) and (.matchFileNames | length == 4)' renovate.json >/dev/null
```
Expected: all validation scripts exit 0 (`All manifests valid`, all Helm applications rendered/validated, no removed APIs for target version); every `test` exits 0.

- [ ] **Step 10: Commit and open PR 1**

```bash
git commit -m "feat(istio): deploy ambient control plane"
git push -u origin feat/istio-ambient
gh pr create --base main --head feat/istio-ambient \
  --title "feat(istio): deploy ambient control plane" \
  --body "Deploys Istio 1.32.2 ambient (base, istiod, cni, ztunnel) via ArgoCD Helm apps with nothing enrolled. Sets Calico workloadSourceSpoofing=Any and groups the four charts in Renovate. Spec: docs/superpowers/specs/2026-12-20-istio-ambient-design.md"
```
**Stop here** until the PR is merged and ArgoCD has synced the applications.

- [ ] **Step 11: Post-merge live verification (PR 1)**

Run and record output:
```bash
kubectl -n argocd get applications istio-base istiod istio-cni ztunnel
# Expected: all Synced/Healthy.
kubectl -n istio-system get deploy istiod
# Expected: 2/2 Ready.
kubectl -n istio-system get ds istio-cni-node ztunnel
# Expected: DESIRED 8 READY 8 AVAILABLE 8 for both (8 nodes).
kubectl get crd -oname | grep -c '\.istio\.io$'
# Expected: 29; also:
kubectl get crd authorizationpolicies.security.istio.io peerauthentications.security.istio.io
kubectl get felixconfiguration default -o jsonpath='{.spec.workloadSourceSpoofing}'; echo
# Expected: Any
kubectl get pods -A -l istio.io/dataplane-mode=ambient --no-headers | wc -l
# Expected: 0 (nothing enrolled).
kubectl get ns -l istio.io/dataplane-mode=ambient --no-headers | wc -l
# Expected: 0
kubectl get httpproxy -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,VALID:.status.conditions[?(@.type=="Valid")].status
# Expected: all Valid statuses True.
kubectl -n istio-system logs ds/istio-cni-node --tail=50 | tail -20
kubectl -n istio-system logs ds/ztunnel --tail=50 | tail -20
# Expected: no crash/error loop.
kubectl -n projectcontour run cni-smoke --rm -i --restart=Never --pod-running-timeout=60s \
  --image=registry.apps.nickv.me/library/busybox:1.38.0 \
  --labels='app=python-envoy-authz' \
  --command -- wget -qO- http://vikunja.default.svc.cluster.local/api/v1/info
# Expected: JSON version/info response (the existing Vikunja NetworkPolicy admits
# projectcontour pods labeled app=python-envoy-authz on 3456; this proves Calico +
# chained istio-cni accepts new pods and DNS/network works).
curl -sk -o /dev/null -w '%{http_code}\n' --max-time 10 https://vikunja.apps.somemissing.info/
# Expected: 401 (existing Contour ext_authz path unchanged).
```
If CNI chain smoke fails, stop and revert PR 1; do not proceed to Task 2.

- [ ] **Step 12: Rollback reference (only if needed)**

Revert the PR commit; verify child Applications removed and existing pods/networking unchanged. For a full uninstall after deleting apps, manually delete Istio CRDs only when intentionally removing Istio (`application.istio-base.yaml` has prune disabled). Reverting the PR also removes the Felix field.

---

### Task 2: Enroll projectcontour data-plane pods (PR 2)

**Files:**
- Modify: `python-envoy-authz.yaml`
- Modify: `vendored/contour/patch-envoy-daemonset.yaml`

**Interfaces:**
- Consumes: Task 1 apps/CRDs/ztunnel/cni; live Envoy ServiceAccount `projectcontour/envoy`.
- Produces: ServiceAccount `projectcontour/python-envoy-authz`; ambient labels on Envoy DaemonSet and authz Deployment pods; NetworkPolicy `projectcontour/python-envoy-authz` with `15008` and link-local ingress rules. Task 3 references the `python-envoy-authz` SA; Task 5 references both Envoy and authz SAs.

- [ ] **Step 1: Create branch from latest `origin/main` (after PR 1 merged and verified)**

```bash
git fetch origin
git switch -c feat/istio-enroll-projectcontour origin/main
test -f docs/superpowers/specs/2026-12-20-istio-ambient-design.md
```

- [ ] **Step 2: Edit `python-envoy-authz.yaml`**

Add the dedicated ServiceAccount document immediately before the `Deployment/python-envoy-authz` document:
```yaml
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: python-envoy-authz
  namespace: projectcontour
```
Add the ambient pod label and ServiceAccount to the Deployment:
```yaml
  template:
    metadata:
      labels:
        app: python-envoy-authz
        istio.io/dataplane-mode: ambient
    spec:
      automountServiceAccountToken: false
      serviceAccountName: python-envoy-authz
```
Keep `automountServiceAccountToken: false`.

Update the comment above the `NetworkPolicy/python-envoy-authz` document from the old kubelet sentence to:
```yaml
# Egress stays unrestricted. Ambient HBONE is tunneled over TCP 15008 and
# kubelet probes are SNATed to 169.254.7.127, so both are allowed below;
# the 5000/5001 rules remain for non-HBONE/plaintext defense.
```
Append two ingress rules to the existing `NetworkPolicy/python-envoy-authz` `spec.ingress` list (keep the existing 5000 and 5001 rules):
```yaml
    - ports:
        - protocol: TCP
          port: 15008
    - from:
        - ipBlock:
            cidr: 169.254.7.127/32
```

- [ ] **Step 3: Edit `vendored/contour/patch-envoy-daemonset.yaml`**

Add the pod-template metadata labels under `spec.template` before `spec`:
```yaml
  template:
    metadata:
      labels:
        istio.io/dataplane-mode: ambient
    spec:
```
The existing strategic merge patch fields (updateStrategy, securityContext, containers, initContainers) remain unchanged.

- [ ] **Step 4: Stage explicit paths, validate, and assert pod/NetworkPolicy values**

```bash
git add python-envoy-authz.yaml vendored/contour/patch-envoy-daemonset.yaml
git diff --cached --stat
sh .ci/validate.sh
sh .ci/validate-pluto.sh
test "$(yq -r 'select(.kind == "ServiceAccount" and .metadata.name == "python-envoy-authz") | .metadata.namespace' python-envoy-authz.yaml)" = "projectcontour"
test "$(yq -r 'select(.kind == "Deployment" and .metadata.name == "python-envoy-authz") | .spec.template.spec.serviceAccountName' python-envoy-authz.yaml)" = "python-envoy-authz"
test "$(yq -r 'select(.kind == "Deployment" and .metadata.name == "python-envoy-authz") | .spec.template.spec.automountServiceAccountToken' python-envoy-authz.yaml)" = "false"
test "$(yq -r 'select(.kind == "Deployment" and .metadata.name == "python-envoy-authz") | .spec.template.metadata.labels["istio.io/dataplane-mode"]' python-envoy-authz.yaml)" = "ambient"
yq -r 'select(.kind == "NetworkPolicy") | .spec.ingress[] | .ports[]? | select(.port == 15008) | .port' python-envoy-authz.yaml
# Expected: 15008
yq -r 'select(.kind == "NetworkPolicy") | .spec.ingress[] | .from[]? | .ipBlock.cidr // empty' python-envoy-authz.yaml
# Expected: 169.254.7.127/32
test "$(kubectl kustomize vendored/contour | yq -r 'select(.kind == "DaemonSet" and .metadata.name == "envoy") | .spec.template.metadata.labels["istio.io/dataplane-mode"]')" = "ambient"
```
Expected: validation scripts pass; assertions exit 0.

- [ ] **Step 5: Commit and open PR 2**

```bash
git commit -m "feat(istio): enroll projectcontour data-plane pods"
git push -u origin feat/istio-enroll-projectcontour
gh pr create --base main --head feat/istio-enroll-projectcontour \
  --title "feat(istio): enroll projectcontour data-plane pods" \
  --body "Enrolls only the Envoy DaemonSet and python-envoy-authz pods in ambient mode, gives authz a dedicated ServiceAccount, and adds HBONE 15008 / link-local probe allowances to its NetworkPolicy. No AuthorizationPolicy is added yet. Spec: docs/superpowers/specs/2026-12-20-istio-ambient-design.md"
```
**Stop here** until PR 2 is merged and ArgoCD has synced.

- [ ] **Step 6: Post-merge live verification (PR 2)**

```bash
kubectl -n argocd get application contour
# Expected: Synced/Healthy.
kubectl -n projectcontour get ds envoy
# Expected: all desired Envoy pods ready (currently 5 on workers); rollout maxUnavailable 0.
kubectl -n projectcontour get pods -l istio.io/dataplane-mode=ambient -o wide
# Expected: all Envoy pods + both python-envoy-authz pods present and Ready; no other projectcontour pods.
kubectl -n projectcontour get deploy python-envoy-authz -o jsonpath='{.spec.template.spec.serviceAccountName}'; echo
# Expected: python-envoy-authz
kubectl -n projectcontour get pods -l app=python-envoy-authz -o custom-columns=POD:.metadata.name,SA:.spec.serviceAccountName,LABEL:.metadata.labels.istio\.io/dataplane-mode
# Expected: both pods SA python-envoy-authz, LABEL ambient, Ready.
kubectl -n projectcontour get networkpolicy python-envoy-authz -o yaml
# Expected: existing 5000/5001 rules plus port 15008 and 169.254.7.127/32 rules.
kubectl -n projectcontour get pods -l app=python-envoy-authz
# Expected: 2/2 Ready; startup/liveness/readiness probes pass (recent restarts 0 after rollout).
kubectl -n projectcontour logs deploy/python-envoy-authz --tail=50
kubectl -n projectcontour logs ds/envoy -c envoy --tail=50
# Expected: no sustained errors.
kubectl get httpproxy -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,VALID:.status.conditions[?(@.type=="Valid")].status
# Expected: all Valid True.
curl -sk -o /dev/null -w '%{http_code}\n' --max-time 10 https://vikunja.apps.somemissing.info/
# Expected: 401 (certless request reaches authz over HBONE; not 403/timeout).
```
Also verify with a valid homelab client certificate that a Contour mTLS route still returns normal content and Vikunja OIDC login still works (Vikunja is still out of mesh at this point). If certless returns `403`/connection failure, inspect the authz startup probe/NetworkPolicy/label before proceeding.

- [ ] **Step 7: Rollback reference**

Revert PR 2; Envoy and authz pods restart out of ambient. NetworkPolicy reductions remain harmless for plaintext and existing 5000/5001 rules continue to restrict plaintext traffic.

---

### Task 3: Add `python-envoy-authz` → Vikunja AuthorizationPolicy (PR 3)

**Files:**
- Create: `istio-authorizationpolicy-vikunja.yaml`

**Interfaces:**
- Consumes: Envoy SA `projectcontour/envoy` and authz SA `projectcontour/python-envoy-authz` from Task 2.
- Produces: `AuthorizationPolicy/vikunja-allow` in `default`, inert until Task 4 enrolls Vikunja; Task 4 relies on this policy to permit Envoy and authz ingress on port 3456.

- [ ] **Step 1: Create branch from latest `origin/main` (after PR 2 merged)**

```bash
git fetch origin
git switch -c feat/istio-vikunja-policy origin/main
```

- [ ] **Step 2: Create `istio-authorizationpolicy-vikunja.yaml`**

```yaml
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: vikunja-allow
  namespace: default
spec:
  selector:
    matchLabels:
      app.kubernetes.io/name: vikunja
      app.kubernetes.io/instance: vikunja
  action: ALLOW
  rules:
  - from:
    - source:
        principals:
        - cluster.local/ns/projectcontour/sa/envoy
    to:
    - operation:
        ports: ["3456"]
  - from:
    - source:
        principals:
        - cluster.local/ns/projectcontour/sa/python-envoy-authz
    to:
    - operation:
        ports: ["3456"]
```

- [ ] **Step 3: Stage, validate, and assert both callers/port**

```bash
git add istio-authorizationpolicy-vikunja.yaml
sh .ci/validate.sh
sh .ci/validate-pluto.sh
test "$(yq -r '.spec.action' istio-authorizationpolicy-vikunja.yaml)" = "ALLOW"
test "$(yq -r '.spec.selector.matchLabels["app.kubernetes.io/name"]' istio-authorizationpolicy-vikunja.yaml)" = "vikunja"
test "$(yq -r '.spec.selector.matchLabels["app.kubernetes.io/instance"]' istio-authorizationpolicy-vikunja.yaml)" = "vikunja"
test "$(yq -r '[.spec.rules[].from[].source.principals[]] | sort | join(",")' istio-authorizationpolicy-vikunja.yaml)" = "cluster.local/ns/projectcontour/sa/envoy,cluster.local/ns/projectcontour/sa/python-envoy-authz"
test "$(yq -r '[.spec.rules[].to[].operation.ports[]] | unique | join(",")' istio-authorizationpolicy-vikunja.yaml)" = "3456"
```
Expected: validation scripts exit 0; assertions exit 0.

- [ ] **Step 4: Commit and open PR 3**

```bash
git commit -m "feat(istio): add Vikunja ingress AuthorizationPolicy"
git push -u origin feat/istio-vikunja-policy
gh pr create --base main --head feat/istio-vikunja-policy \
  --title "feat(istio): add Vikunja ingress AuthorizationPolicy" \
  --body "Adds an ALLOW policy for Vikunja port 3456 limited to the existing Envoy and python-envoy-authz callers. Inert until the Vikunja pod is enrolled in the next PR. Spec: docs/superpowers/specs/2026-12-20-istio-ambient-design.md"
```
**Stop here** until PR 3 is merged and verified.

- [ ] **Step 5: Post-merge verification (PR 3)**

```bash
kubectl -n default get authorizationpolicy vikunja-allow
# Expected: present, age increases; Vikunja is still not ambient.
kubectl -n default get pods -l app.kubernetes.io/name=vikunja -o custom-columns=POD:.metadata.name,LABEL:.metadata.labels.istio\.io/dataplane-mode
# Expected: LABEL <none> (inert policy).
curl -sk -o /dev/null -w '%{http_code}\n' --max-time 10 https://vikunja.apps.somemissing.info/
# Expected: 401 unchanged; existing Vikunja login/API paths still work.
```
If any Vikunja traffic changes while it is unenrolled, stop and inspect whether the pod was unexpectedly enrolled.

- [ ] **Step 6: Rollback reference**

Revert PR 3; while Vikunja is unenrolled this is a no-op. If already past Task 4, revert/disable enrollment together with this policy.

---

### Task 4: Enroll Vikunja pods (PR 4)

**Files:**
- Modify: `vikunja.yaml`
- Modify: `application.vikunja.yaml`

**Interfaces:**
- Consumes: Task 1 ambient data plane; Task 3 `AuthorizationPolicy/vikunja-allow` (already allows Envoy/authz); authz SA from Task 2.
- Produces: `ServiceAccount/default/vikunja`; ambient label and `serviceAccountName: vikunja` on the Vikunja Deployment pod; Vikunja NetworkPolicy with `15008` + link-local ingress rules. Task 5 references `default/vikunja`.

- [ ] **Step 1: Create branch from latest `origin/main` (after PR 3 merged)**

```bash
git fetch origin
git switch -c feat/istio-enroll-vikunja origin/main
```

- [ ] **Step 2: Edit `vikunja.yaml`**

Add the dedicated ServiceAccount document before the `NetworkPolicy/vikunja` document:
```yaml
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: vikunja
  namespace: default
```
Update the NetworkPolicy comment that says kubelet probes rely on Calico's node allowance to explain the ambient allowances. Append these two ingress rules to `NetworkPolicy/vikunja` `spec.ingress` (keep the existing Envoy/authz 3456 rule):
```yaml
    - ports:
        - protocol: TCP
          port: 15008
    - from:
        - ipBlock:
            cidr: 169.254.7.127/32
```

- [ ] **Step 3: Edit `application.vikunja.yaml`**

Under `spec.source.helm.valuesObject.vikunja`, add these fields (under the existing `vikunja:` map, alongside `image`, `podSecurityContext`, etc.):
```yaml
          podLabels:
            istio.io/dataplane-mode: ambient
          serviceAccount:
            create: false
            name: vikunja
          automountServiceAccountToken: false
```
Keep all existing Vikunja values/config unchanged. Confirm the Vikunja bootstrap hook Job does not receive `podLabels` (it is defined in `additionalObjects` and stays non-ambient).

- [ ] **Step 4: Stage, validate, and assert SA/labels/NetworkPolicy/chart values**

```bash
git add vikunja.yaml application.vikunja.yaml
git diff --cached --stat
sh .ci/validate.sh
sh .ci/validate-helm.sh
sh .ci/validate-pluto.sh
test "$(yq -r 'select(.kind == "ServiceAccount" and .metadata.name == "vikunja") | .metadata.namespace' vikunja.yaml)" = "default"
yq -r 'select(.kind == "NetworkPolicy") | .spec.ingress[] | .ports[]? | select(.port == 15008) | .port' vikunja.yaml
# Expected: 15008
yq -r 'select(.kind == "NetworkPolicy") | .spec.ingress[] | .from[]? | .ipBlock.cidr // empty' vikunja.yaml
# Expected: 169.254.7.127/32
test "$(yq -r '.spec.source.helm.valuesObject.vikunja.podLabels["istio.io/dataplane-mode"]' application.vikunja.yaml)" = "ambient"
test "$(yq -r '.spec.source.helm.valuesObject.vikunja.serviceAccount.name' application.vikunja.yaml)" = "vikunja"
test "$(yq -r '.spec.source.helm.valuesObject.vikunja.serviceAccount.create' application.vikunja.yaml)" = "false"
test "$(yq -r '.spec.source.helm.valuesObject.vikunja.automountServiceAccountToken' application.vikunja.yaml)" = "false"
```
Expected: all validators and assertions pass.

- [ ] **Step 5: Commit and open PR 4**

```bash
git commit -m "feat(istio): enroll Vikunja pod"
git push -u origin feat/istio-enroll-vikunja
gh pr create --base main --head feat/istio-enroll-vikunja \
  --title "feat(istio): enroll Vikunja pod" \
  --body "Enrolls the Vikunja pod in ambient mode with dedicated ServiceAccount default/vikunja and adds HBONE 15008 / link-local probe allowances to its NetworkPolicy. Spec: docs/superpowers/specs/2026-12-20-istio-ambient-design.md"
```
**Stop here** until PR 4 is merged and ArgoCD has synced.

- [ ] **Step 6: Post-merge live verification (PR 4)**

```bash
kubectl -n default get sa vikunja
kubectl -n default get pods -l app.kubernetes.io/name=vikunja -o custom-columns=POD:.metadata.name,SA:.spec.serviceAccountName,AMBIENT:.metadata.labels.istio\.io/dataplane-mode,AUTOMOUNT:.spec.automountServiceAccountToken
# Expected: pod Ready, SA vikunja, AMBIENT ambient, AUTOMOUNT false.
kubectl -n default get networkpolicy vikunja -o yaml
# Expected: existing 3456 Envoy/authz rule plus 15008 and 169.254.7.127/32 rules.
kubectl -n default logs deploy/vikunja --tail=100
# Expected: no DB/startup errors; readiness/liveness probes passing.
curl -sk -o /dev/null -w '%{http_code}\n' --max-time 10 https://vikunja.apps.somemissing.info/
# Expected: 401 (Envoy->authz allowed, not 403/502).
```
Positive authz→Vikunja identity test (temporary ambient pod using the authz SA):
```bash
kubectl -n projectcontour run authz-to-vikunja-allow --rm -i --restart=Never --pod-running-timeout=60s \
  --image=registry.apps.nickv.me/library/busybox:1.38.0 \
  --labels='istio.io/dataplane-mode=ambient' \
  --overrides='{"apiVersion":"v1","spec":{"serviceAccountName":"python-envoy-authz"}}' \
  --command -- wget -T 10 -qO- http://vikunja.default.svc.cluster.local/api/v1/info
# Expected: JSON version/info response (authz SA allowed on port 3456).
```
Negative non-allowed ambient identity test:
```bash
kubectl -n default run vikunja-deny-test --rm -i --restart=Never --pod-running-timeout=60s \
  --image=registry.apps.nickv.me/library/busybox:1.38.0 \
  --labels='istio.io/dataplane-mode=ambient' \
  --overrides='{"apiVersion":"v1","spec":{"serviceAccountName":"default"}}' \
  --command -- wget -T 5 -qO- http://vikunja.default.svc.cluster.local/api/v1/info
# Expected: connection failure/timeout (not JSON; default SA not allowed).
```
Also verify with a valid homelab client certificate that Vikunja loads over Contour and that OIDC login/federation works (Vikunja→authz 5001 is still permitted until Task 5; authz→Vikunja is allowed by the policy). Check that Vikunja→Postgres `default-rw:5432` still works via Vikunja logs/database-backed API response.

- [ ] **Step 7: Rollback reference**

Revert PR 4; Vikunja returns to non-ambient/default SA and the original NetworkPolicy. Task 3's policy becomes inert again. Verify the pod is Ready and Contour routes work.

---

### Task 5: Add Contour → `python-envoy-authz` AuthorizationPolicy (PR 5)

**Files:**
- Create: `istio-authorizationpolicy-python-envoy-authz.yaml`

**Interfaces:**
- Consumes: Envoy SA `projectcontour/envoy`, authz SA `projectcontour/python-envoy-authz`, Vikunja SA `default/vikunja` (all enrolled by Tasks 2 and 4).
- Produces: `AuthorizationPolicy/python-envoy-authz-allow` in `projectcontour` enforcing Envoy→5000 and Vikunja→5001 only; completes the identity gate.

- [ ] **Step 1: Create branch from latest `origin/main` (after PR 4 merged)**

```bash
git fetch origin
git switch -c feat/istio-authz-policy origin/main
```

- [ ] **Step 2: Create `istio-authorizationpolicy-python-envoy-authz.yaml`**

```yaml
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: python-envoy-authz-allow
  namespace: projectcontour
spec:
  selector:
    matchLabels:
      app: python-envoy-authz
  action: ALLOW
  rules:
  - from:
    - source:
        principals:
        - cluster.local/ns/projectcontour/sa/envoy
    to:
    - operation:
        ports: ["5000"]
  - from:
    - source:
        principals:
        - cluster.local/ns/default/sa/vikunja
    to:
    - operation:
        ports: ["5001"]
```

- [ ] **Step 3: Stage, validate, and assert both peer/port rules**

```bash
git add istio-authorizationpolicy-python-envoy-authz.yaml
sh .ci/validate.sh
sh .ci/validate-pluto.sh
test "$(yq -r '.spec.action' istio-authorizationpolicy-python-envoy-authz.yaml)" = "ALLOW"
test "$(yq -r '.spec.selector.matchLabels.app' istio-authorizationpolicy-python-envoy-authz.yaml)" = "python-envoy-authz"
test "$(yq -r '[.spec.rules[].from[].source.principals[]] | sort | join(",")' istio-authorizationpolicy-python-envoy-authz.yaml)" = "cluster.local/ns/default/sa/vikunja,cluster.local/ns/projectcontour/sa/envoy"
test "$(yq -r '[.spec.rules[].to[].operation.ports[]] | sort | join(",")' istio-authorizationpolicy-python-envoy-authz.yaml)" = "5000,5001"
```
Expected: validators and assertions pass. Verify the mapping too: use `yq -o=json` and check the Envoy principal rule has port `5000` and the Vikunja principal rule has port `5001` before committing.

- [ ] **Step 4: Commit and open PR 5**

```bash
git commit -m "feat(istio): restrict python-envoy-authz to Contour and Vikunja"
git push -u origin feat/istio-authz-policy
gh pr create --base main --head feat/istio-authz-policy \
  --title "feat(istio): restrict python-envoy-authz to Contour and Vikunja" \
  --body "Adds the L4 AuthorizationPolicy on python-envoy-authz allowing only projectcontour/envoy on port 5000 and default/vikunja on port 5001. Both sources are already enrolled. Spec: docs/superpowers/specs/2026-12-20-istio-ambient-design.md"
```
**Stop here** until PR 5 is merged and ArgoCD has synced.

- [ ] **Step 5: Post-merge positive verification (PR 5)**

```bash
kubectl -n projectcontour get authorizationpolicy python-envoy-authz-allow -o yaml
curl -sk -o /dev/null -w '%{http_code}\n' --max-time 10 https://vikunja.apps.somemissing.info/
# Expected: 401 from ext_authz (not 403/timeout), proving Envoy->authz:5000 works.
```
Positive Vikunja→authz:5001 identity test (ambient pod with SA `vikunja`):
```bash
kubectl -n default run authz-vikunja-allow --rm -i --restart=Never --pod-running-timeout=60s \
  --image=curlimages/curl:8.11.1 \
  --labels='istio.io/dataplane-mode=ambient' \
  --overrides='{"apiVersion":"v1","spec":{"serviceAccountName":"vikunja"}}' \
  --command -- curl -sk --max-time 10 -o /dev/null -w '%{http_code}\n' https://python-envoy-authz.projectcontour:5001/healthz
# Expected: 200.
```
Positive probe check after policy:
```bash
kubectl -n projectcontour rollout restart deployment/python-envoy-authz
kubectl -n projectcontour rollout status deployment/python-envoy-authz --timeout=120s
kubectl -n projectcontour get pods -l app=python-envoy-authz
# Expected: rollout succeeds, both pods 2/2 Ready; startup HTTP probe passes under the link-local allowance.
```
Also verify a valid client-certicated Contour route and Vikunja OIDC login end to end, and confirm `kubectl get httpproxy -A` still shows all Valid True.

- [ ] **Step 6: Post-merge negative verification (PR 5)**

Run temporary ambient pods with the wrong identities (expected connection failure/timeout, not HTTP response):
```bash
# Non-allowed SA cannot reach authz:5001.
kubectl -n default run authz-deny-default --rm -i --restart=Never --pod-running-timeout=60s \
  --image=curlimages/curl:8.11.1 \
  --labels='istio.io/dataplane-mode=ambient' \
  --overrides='{"apiVersion":"v1","spec":{"serviceAccountName":"default"}}' \
  --command -- curl -sk --max-time 5 -o /dev/null -w '%{http_code}\n' https://python-envoy-authz.projectcontour:5001/healthz
# Expected: failure (000/timeout), no 200.

# Envoy SA cannot call port 5001 (only port 5000 is allowed).
kubectl -n projectcontour run authz-deny-envoy-5001 --rm -i --restart=Never --pod-running-timeout=60s \
  --image=curlimages/curl:8.11.1 \
  --labels='istio.io/dataplane-mode=ambient' \
  --overrides='{"apiVersion":"v1","spec":{"serviceAccountName":"envoy"}}' \
  --command -- curl -sk --max-time 5 -o /dev/null -w '%{http_code}\n' https://python-envoy-authz.projectcontour:5001/healthz
# Expected: failure.

# Vikunja SA cannot call port 5000 (only port 5001 is allowed).
kubectl -n default run authz-deny-vikunja-5000 --rm -i --restart=Never --pod-running-timeout=60s \
  --image=curlimages/curl:8.11.1 \
  --labels='istio.io/dataplane-mode=ambient' \
  --overrides='{"apiVersion":"v1","spec":{"serviceAccountName":"vikunja"}}' \
  --command -- curl -sk --max-time 5 -o /dev/null -w '%{http_code}\n' https://python-envoy-authz.projectcontour:5000/
# Expected: failure.

# Non-ambient/plaintext source also cannot reach authz:5001.
kubectl -n default run authz-deny-plaintext --rm -i --restart=Never --pod-running-timeout=60s \
  --image=curlimages/curl:8.11.1 \
  --overrides='{"apiVersion":"v1","spec":{"serviceAccountName":"default"}}' \
  --command -- curl -sk --max-time 5 -o /dev/null -w '%{http_code}\n' https://python-envoy-authz.projectcontour:5001/healthz
# Expected: failure.
```
If any negative test unexpectedly succeeds, stop, remove/revert the policy or fix the issue before proceeding.

- [ ] **Step 7: Rollback reference**

Revert PR 5; the AuthorizationPolicy is removed and ambient default-allow returns. Calico rules still guard non-HBONE plaintext, but HBONE traffic to authz would be unrestricted; if reverting due to a security concern, also revert Task 4 and Task 2 enrollment.

---

### Task 6: Audit Vikunja stack and record runbook (PR 6)

**Files:**
- Create: `docs/istio-ambient-runbook.md`

**Interfaces:**
- Consumes: all policies/workloads from Tasks 1–5.
- Produces: audit record and durable runbook for the ambient enrollment; no manifest changes are expected unless the audit finds an unexpected caller.

- [ ] **Step 1: Create branch from latest `origin/main` (after PR 5 merged)**

```bash
git fetch origin
git switch -c docs/istio-vikunja-audit origin/main
```

- [ ] **Step 2: Run the stack audit and capture evidence**

```bash
kubectl get authorizationpolicy -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,ACTION:.spec.action
kubectl get networkpolicy -A
kubectl get pods -A -l istio.io/dataplane-mode=ambient -o wide
kubectl -n default get pods --show-labels
kubectl -n default get networkpolicy vikunja -o yaml
kubectl -n projectcontour get networkpolicy python-envoy-authz -o yaml
rg -n 'python-envoy-authz|vikunja\.default|VIKUNJA_AUTH_OPENID|VIKUNJA_API_BASE|3456|5000|5001' --glob '*.yaml' --glob '!vendored/**'
```
Expected audit result: the only Vikunja/authz callers are the four matrix rows in the spec:
- Envoy (`projectcontour/envoy`) → Vikunja `3456` (Task 3 policy).
- `python-envoy-authz` (`projectcontour/python-envoy-authz`) → Vikunja `3456` (Task 3 policy).
- Vikunja (`default/vikunja`) → `python-envoy-authz` `5001` (Task 5 policy).
- Envoy → `python-envoy-authz` `5000` (Task 5 policy).
- Kubelet probes are link-local and exempt; Vikunja → CNPG `default-rw:5432` is out-of-mesh and needs no policy now; the bootstrap Job is not enrolled and talks only to Postgres.
If any additional caller appears, stop and report it rather than adding a broad rule; update the design first.

- [ ] **Step 3: Create `docs/istio-ambient-runbook.md`**

Include these sections and exact facts:
1. **Enrolled workloads and identities** — Envoy DaemonSet (`projectcontour/envoy`), `python-envoy-authz` (`projectcontour/python-envoy-authz`), Vikunja (`default/vikunja`); pod-level `istio.io/dataplane-mode: ambient`; no namespaces enrolled; no waypoint/Gateway API.
2. **Policies** — table of `AuthorizationPolicy/vikunja-allow` (`default`, selector labels, Envoy/authz principals → `3456`) and `AuthorizationPolicy/python-envoy-authz-allow` (`projectcontour`, selector `app: python-envoy-authz`, Envoy → `5000`, Vikunja → `5001`), plus the NetworkPolicy `15008`/`169.254.7.127/32` allowances.
3. **Traffic matrix and audit result** — the matrix above, plus explicit statement that no additional Vikunja-stack AuthorizationPolicy is needed today; Postgres/CNPG remains out-of-mesh (future enrollment would need an allow rule from `default/vikunja` on `5432`, plus CNPG self-replication/metrics rules).
4. **Validation commands** — the positive and negative smoke checks from PRs 5 and 6, and how to check `istio.io/dataplane-mode=ambient` pods and AuthorizationPolicies.
5. **Rollback order** — revert PR 5 policy first for authz enforcement issues, then PR 4 Vikunja enrollment, then PR 2 projectcontour enrollment; Task 1 full uninstall requires deleting apps and manually deleting Istio CRDs because base prune is off.
6. **Operational notes** — do not add `AuthorizationPolicy` to Envoy ingress or set namespace-wide STRICT; keep `workloadSourceSpoofing: Any` in Calico FelixConfiguration; check probe/15008 allowances before enrolling any new pod; Gateway API/waypoint deferred.

- [ ] **Step 4: Stage, diff-check, commit, and open PR 6**

```bash
git add docs/istio-ambient-runbook.md
git diff --cached --check
git commit -m "docs(istio): add ambient mesh runbook and stack audit"
git push -u origin docs/istio-vikunja-audit
gh pr create --base main --head docs/istio-vikunja-audit \
  --title "docs(istio): add ambient mesh runbook and stack audit" \
  --body "Records the Vikunja-stack AuthorizationPolicy audit: only the Envoy/authz <-> Vikunja and Envoy <-> authz paths need policies today; Postgres stays out of mesh. Adds the operational runbook and rollback order. Spec: docs/superpowers/specs/2026-12-20-istio-ambient-design.md"
```
Expected: no manifest changes in this PR; audit evidence confirms the existing matrix.

- [ ] **Step 5: Post-merge verification**

Confirm `kubectl get authorizationpolicy -A` still shows only the two intended policies and no workload other than Envoy, authz, and Vikunja has the ambient label. Report completion and any follow-up (Postgres enrollment) separately.
