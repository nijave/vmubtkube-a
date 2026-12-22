# Istio Ambient Deployment and Staged Enrollment Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Deploy Istio 1.32.2 in ambient mode via ArgoCD Helm applications with nothing enrolled, then in separate PRs enroll Contour's Envoy, enroll Vikunja, pre-stage the complete `python-envoy-authz` ALLOW policy, enroll `python-envoy-authz`, add the Vikunja ALLOW policy, and audit the stack so L4 mTLS identity allowlists are enforced without an interim cross-port gap.

**Architecture:** Four ArgoCD Helm-source Applications (`base`, `istiod` with `profile=ambient`, `cni` with `profile=ambient`, `ztunnel`) in `istio-system`; pod-level ambient labels on selected pods only, enrolled in the safe order Envoy → Vikunja → pre-stage authz policy → authz → Vikunja policy; dedicated ServiceAccounts for source identities; NetworkPolicy HBONE/probe allowances; Istio `AuthorizationPolicy` ALLOW rules with principals and workload ports.

**Tech Stack:** ArgoCD Helm-source Applications, Istio 1.32.2 ambient, Kubernetes manifests, Calico NetworkPolicy, kubeconform, pluto, Renovate, Contour/Envoy, python-envoy-authz, Vikunja chart.

**Spec:** `docs/superpowers/specs/2026-12-20-istio-ambient-design.md`

> **Status (post-rollout reconciliation, 2026-12-21):** every task below is
> complete — all PRs merged and live-verified. Current state follows the
> runbook (`docs/istio-ambient-runbook.md`) and the design's reconciliation
> section: mesh-wide default deny (`istio-system/allow-nothing`) is live and
> `envoy-allow-all` is the required boundary policy; the Vikunja and
> `python-envoy-authz` NetworkPolicies were removed by #1835, so the
> AuthorizationPolicy is the sole ingress layer for both; NetworkPolicy rules
> never pair an inner app port with `15008` for meshed sources (Calico sees
> only outer `15008` for HBONE); enrollment remains pod-level today with the
> runbook's namespace target deferred until every pod in the namespace has
> its own ALLOW policy; and Calico `workloadSourceSpoofing` stays Disabled,
> with the `FelixConfiguration/default` gate plus the narrow PodCIDR
> annotation added together only if RPF drops are observed. Historical steps
> are preserved as written; statements superseded by the reconciliation are
> corrected inline.

## Global Constraints

- **One PR per task.** Each task runs on its own branch based on the latest `origin/main`; open its PR, and do not start the next task until the previous PR is merged, synced by ArgoCD, and its live verification passes. Never combine two phases in one PR.
- **Git hygiene:** preserve unrelated working-tree changes (`dependabot-status.sh` may show as `AD` in other checkouts); use an isolated worktree/branch if needed; stage explicit paths only; never use blanket `git add`; never push to `main`.
- **Chart source/version:** `repoURL: https://blob.istio.io/istio-release/charts`, `targetRevision: 1.32.2` for all four charts. Release names: `istio-base`, `istiod`, `istio-cni`, `ztunnel`. Namespace: `istio-system`. Base application has automated prune disabled and no ArgoCD `resources-finalizer.argocd.argoproj.io` finalizer (the finalizer would cascade-delete CRDs on Application deletion). Both base and istiod ignore runtime webhook `caBundle`/`failurePolicy` drift. Base deletion orphans 15 CRDs, `ServiceAccount/istio-reader-service-account`, and `ValidatingWebhookConfiguration/istiod-default-validator`; rollback/uninstall must explicitly delete that webhook before deleting istiod/namespace/CRDs.
- **Cluster facts:** Kubernetes 1.37.3; Calico 3.33.1 iptables (`bpfEnabled: false`, `nftablesMode: Disabled`); Calico CNI config file `10-calico.conflist`, `binDir /opt/cni/bin`, `confDir /etc/cni/net.d`. Do not change FelixConfiguration in Task 1: `workloadSourceSpoofing` only affects pods with `cni.projectcalico.org/allowedSourcePrefixes`, and Istio 1.32.2 adds no such annotation to its charts, so it stays at its default (`Disabled`); add both `workloadSourceSpoofing: Any` on `FelixConfiguration/default` and the narrow `192.168.224.0/20` PodCIDR annotation together (never `0.0.0.0/0`), plus an admission-restriction follow-up for the annotation, only if PR 3/PR 5 traffic actually shows RPF drops.
- **Resource values (exact):** istiod `profile: ambient`, `autoscaleEnabled: false`, `replicaCount: 2`, requests `100m`/`256Mi`, limits `1000m`/`1Gi`; istio-cni `profile: ambient`, `cniConfFileName: 10-calico.conflist`, requests `50m`/`64Mi`, limits `200m`/`256Mi`; ztunnel requests `50m`/`128Mi`, limits `500m`/`512Mi`.
- **Enrollment scope and order:** pod-level label `istio.io/dataplane-mode: ambient` only, on: Envoy DaemonSet pods (Task 2), Vikunja Deployment pods (Task 3), `python-envoy-authz` Deployment pods (Task 5). Do not label namespaces (pod-level enrollment is the current cluster state; the runbook's enrollment target is the namespace, deferred per runbook pattern rule 6 until every pod in the namespace has its own ALLOW policy); do not enroll the Contour controller, OTel collectors, CNPG Postgres, or the Vikunja bootstrap Job. No sidecars, Gateway API CRDs, waypoints, or `PeerAuthentication`. Envoy also gets the Alpha `ambient.istio.io/bypass-inbound-capture: "true"` annotation in Task 2 so external `envoy-lb` inbound bypasses ztunnel while Envoy outbound remains captured. Do not enroll authz before Task 5; Task 4 pre-stages its policy while authz is still unmeshed.
- **Identity names:** Envoy `cluster.local/ns/projectcontour/sa/envoy`; authz `cluster.local/ns/projectcontour/sa/python-envoy-authz`; Vikunja `cluster.local/ns/default/sa/vikunja`. Policies use workload ports: Envoy→authz `5000`, Vikunja→authz `5001`, Envoy/authz→Vikunja `3456`.
- **NetworkPolicy/AuthorizationPolicy pattern:** per the runbook "NetworkPolicy and AuthorizationPolicy pattern", a meshed workload's AuthorizationPolicy with source principals and destination ports is its only access policy; NetworkPolicy remains only for unmeshed workloads, transitional meshed workloads with an unmeshed PodCIDR `ipBlock` caller whose port the source selector narrows, or `bypass-inbound-capture` boundary workloads. For meshed HBONE traffic Calico sees only the outer TCP `15008` — never the inner port or the identity — so never pair an inner app port with `15008` for meshed sources (that fails open if ztunnel capture is lost); a transitional NetworkPolicy allows only outer `15008` from source-specific meshed peers plus link-local `169.254.7.127/32` on probe ports, with inner ports only for the unmeshed source. Historical note: Tasks 3 and 5 added TCP `15008` to each existing source-specific ingress rule (Vikunja rules `3456,15008`; authz Envoy rule `5000,15008` and Vikunja rule `5001,15008`) plus a separate `169.254.7.127/32` probe rule, with no `from`-less `15008` rule; #1835 later removed both NetworkPolicies entirely once all callers were meshed, so neither workload has a NetworkPolicy today. Cluster is IPv4 single-stack.
- **Strict reverse rollback order:** PR 6 → PR 5 → PR 4 → PR 3 → PR 2 → PR 1. Never revert an earlier phase while a later phase is live; full uninstall unenrolls all pods before removing CNI/ztunnel. Under the live mesh-wide default deny (`istio-system/allow-nothing`), removing a sole ALLOW policy while the workload is still enrolled denies its captured inbound traffic (fail-closed), not default-allow; unmesh the workload first before deleting its ALLOW policy, and removing `allow-nothing` itself is what restores default-allow (security relaxation). For enrollment rollbacks, remove ambient labels/annotations and SA references first and wait for workload rollouts, then remove any NetworkPolicy additions (historical: the Vikunja/authz `15008`/link-local additions were removed along with the NetworkPolicies themselves in #1835; neither workload has a NetworkPolicy today), then remove the dedicated SA after rollout. Delete orphaned `ValidatingWebhookConfiguration/istiod-default-validator` before deleting istiod/namespace/CRDs; recover stale per-node CNI entries before removing `/opt/cni/bin/istio-cni`. Base CRDs remain orphaned on app deletion (manual cleanup only for full uninstall).
- **Temporary test safety:** probes that reuse a workload/Service selector label must run as short-lived owner-controlled Jobs (never bare Pods that controllers such as the Envoy DaemonSet could adopt), with a never-true `readinessGates` condition so they never become a Service endpoint, `automountServiceAccountToken: false`, a bounded deadline, and explicit cleanup. Prefer a unique label when no NetworkPolicy selector needs to match. Verify production controllers remain unchanged. Never print real certs/keys/tokens in command output.
- **Validation:** new untracked files are invisible to `.ci/validate.sh`/`.ci/validate-pluto.sh` because they enumerate `git ls-files`; stage explicit paths (or `git add -N`) before running validators. Run `sh .ci/validate.sh`, and the Helm/pluto scripts where indicated below. Tests are manifest assertions plus live smoke/negative checks; paste actual command results in the PR description. Verify CNI/ztunnel health on every pod/node, not one sampled pod, and capture ztunnel workload/identity/denial evidence for mesh claims. Run the caller inventory before enforcement (Task 1 baseline, Task 4 before authz enrollment, Task 7 audit with observed traffic).
- **No real secrets:** do not print or commit client private keys, tokens, or Secret values while running smoke tests.

## Review Focus

1. **Base CRDs pruned, cascaded, or webhook drift:** an `istio-base` app with prune enabled or the resources finalizer can delete all Istio CRDs on app/root deletion; missing webhook `ignoreDifferences` lets selfHeal revert istiod's patched `caBundle`/`failurePolicy`. Pinned in Task 1 by `yq` assertions on `prune: false`, absent base finalizers, `ignoreDifferences`, waves `-11/-10/-9/-8/-7`, CI render, live CRD/webhook checks, and a wait to confirm the apps stay Synced. Sync waves only order application; live checks confirm CRD establishment before enrollment.
2. **Calico CNI chain/RPF breaks networking or ambient HBONE:** istio-cni edits `10-calico.conflist`; `workloadSourceSpoofing` only works for annotated pods and is left unchanged by default; pinned in Task 1 by all-node fresh-pod smoke, and in Tasks 3 and 5 by enrolled-pod annotation checks plus ztunnel workload/identity evidence (not just certless `403` ext_authz reachability), adding the `FelixConfiguration/default` gate and narrow PodCIDR annotation together only if RPF drops appear.
3. **NetworkPolicy misses TCP 15008, opens 15008 too broadly, pairs an inner port with 15008, or misses link-local probe SNAT:** probes fail, ambient HBONE is blocked, or a rule that pairs an inner app port with `15008` for meshed sources fails open if ztunnel capture is lost; for meshed HBONE traffic Calico sees only the outer `15008` and cannot enforce the inner port or the identity. Pinned in Tasks 3 and 5 (historical) by `yq` assertions that `15008` is only on existing source-specific rules plus `169.254.7.127/32`, and by pod readiness/probe checks and Calico port-separation probes; under the current pattern (post-#1835) meshed workloads carry no NetworkPolicy at all and the mesh-wide default deny is fail-closed.
4. **ALLOW policy applied early or with a missing peer rule:** an incomplete ALLOW denies valid Vikunja/Contour traffic; pinned in Task 4 by pre-staging both authz peer/port rules while authz is unmeshed and checking the policy is inert, and in Task 6 by asserting both Vikunja callers atomically after both callers are enrolled; positive/negative live tests run in Tasks 5 and 6.
5. **Wrong ServiceAccount/label/principal or Service-vs-workload port:** policy silently fails open or denies the allowed caller; pinned in Tasks 2/3/5/6 by SA/label assertions, and in Tasks 5 and 6 by Job-owned allow/deny probes using Calico-admitted labels, never-true readiness gates, automount off, direct pod-IP port checks, same-protocol gRPC probes, and cross-port denial checks.

## Temporary probe Job helper (Tasks 3, 5, and 6)

Use short-lived Job-owned pods instead of bare Pods so the production Envoy DaemonSet cannot adopt them. Each probe gets a never-true readinessGate (so it never joins Service endpoints), `automountServiceAccountToken: false`, a bounded deadline, and explicit cleanup. Create this helper once; it writes only workload identity/status/log output, never certificates or private keys. For probes outside `projectcontour` that need the authz CA, create a temporary Secret in that namespace containing only the public `ca.crt`, pass its name as the optional eighth argument, and delete it after the probe.

```bash
cat > /tmp/istio-probe-job.sh <<'SCRIPT'
#!/usr/bin/env bash
set -euo pipefail
# usage: istio-probe-job.sh NAME NAMESPACE LABELS(k=v,...) SA IMAGE COMMAND [mount_ca:true|false] [ca_secret]
name=$1; ns=$2; labels_csv=$3; sa=$4; image=$5; cmd=$6; mount_ca=${7:-false}; ca_secret=${8:-python-envoy-authz-tls-cert}
labels_json=$(printf '%s\n' "$labels_csv" | awk -F, 'BEGIN{printf "{"} {for(i=1;i<=NF;i++){split($i,a,"="); printf "%s\"%s\":\"%s\"", (i>1?",":""), a[1], a[2]}} END{printf "}"}')
if [ "$mount_ca" = true ]; then
  volumes=$(jq -cn --arg s "$ca_secret" '[{name:"ca",secret:{secretName:$s,items:[{key:"ca.crt",path:"ca.crt"}]}}]')
  mounts='[{"name":"ca","mountPath":"/var/lib/tls","readOnly":true}]'
else
  volumes='[]'; mounts='[]'
fi
jq -n --arg name "$name" --arg ns "$ns" --argjson labels "$labels_json" --arg sa "$sa" --arg image "$image" --arg cmd "$cmd" --argjson volumes "$volumes" --argjson mounts "$mounts" '
  {apiVersion:"batch/v1", kind:"Job", metadata:{name:$name, namespace:$ns},
   spec:{backoffLimit:0, activeDeadlineSeconds:90, ttlSecondsAfterFinished:300,
     template:{metadata:{labels:$labels},
       spec:{automountServiceAccountToken:false, restartPolicy:"Never", serviceAccountName:$sa,
         readinessGates:[{conditionType:"test.somemissing.info/never-ready"}],
         volumes:$volumes,
         containers:[{name:"probe", image:$image, command:["sh","-c",$cmd], volumeMounts:$mounts}]}}}}' \
  | kubectl -n "$ns" apply -f -
for i in $(seq 1 150); do
  succeeded=$(kubectl -n "$ns" get job "$name" -o jsonpath='{.status.succeeded}' 2>/dev/null || true)
  failed=$(kubectl -n "$ns" get job "$name" -o jsonpath='{.status.failed}' 2>/dev/null || true)
  if [ "${succeeded:-0}" -ge 1 ] || [ "${failed:-0}" -ge 1 ]; then break; fi
  sleep 1
done
kubectl -n "$ns" get job "$name"
kubectl -n "$ns" get pods -l job-name="$name" -o wide
kubectl -n "$ns" logs job/"$name" --tail=50 || true
kubectl -n "$ns" delete job "$name" --wait=true --cascade=foreground >/dev/null
SCRIPT
chmod +x /tmp/istio-probe-job.sh
```

For `:5000` probes set `PROBE_IMAGE=$(kubectl -n projectcontour get deploy python-envoy-authz -o jsonpath='{.spec.template.spec.containers[?(@.name=="python-envoy-authz")].image}')` and mount the CA cert; the image already contains `grpc_health_probe` and `/bin/sh` (verified live).

---

### Task 1: Deploy Istio ambient control plane (PR 1)

**Files:**
- Create: `namespace.istio.yaml`
- Create: `application.istio-base.yaml`
- Create: `application.istiod.yaml`
- Create: `application.istio-cni.yaml`
- Create: `application.istio-ztunnel.yaml`
- Modify: `renovate.json`
- Modify: `.mergify.yml`

**Interfaces:**
- Consumes: existing ArgoCD root app, `argocd` namespace, Calico 3.33.1 on all nodes, `application.external-secrets.yaml` Application syncPolicy shape.
- Produces: `Namespace/istio-system`; Istio CRDs including `security.istio.io/v1 AuthorizationPolicy`; child Applications `istio-base`, `istiod`, `istio-cni`, `ztunnel`; ztunnel/CNI ready on all 8 nodes. Later tasks consume the CRDs, node agents, and ztunnel. No Calico/Felix change in this task.

- [ ] **Step 1: Create a clean implementation branch from current `origin/main`**

Run:
```bash
git fetch origin
git switch -c feat/istio-ambient origin/main
git branch --show-current
test -f docs/superpowers/specs/2026-12-20-istio-ambient-design.md
kubectl get httpproxy -A -o json | jq -r '.items[] | [.metadata.namespace, .metadata.name, ([.status.conditions[]? | select(.type == "Valid") | .status][0] // "Unknown")] | @tsv' | sort > /tmp/httpproxy-before-pr1.txt
```
Expected: branch is `feat/istio-ambient`; the design doc exists (the docs PR must be merged first); baseline HTTPProxy status file captured for comparison in Step 11.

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
spec:
  project: default
  destination:
    server: "https://kubernetes.default.svc"
    namespace: istio-system
  ignoreDifferences:
  - group: admissionregistration.k8s.io
    kind: ValidatingWebhookConfiguration
    jqPathExpressions:
    - .webhooks[]?.clientConfig.caBundle
    - .webhooks[]?.failurePolicy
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
  ignoreDifferences:
  - group: admissionregistration.k8s.io
    kind: ValidatingWebhookConfiguration
    jqPathExpressions:
    - .webhooks[]?.clientConfig.caBundle
    - .webhooks[]?.failurePolicy
  - group: admissionregistration.k8s.io
    kind: MutatingWebhookConfiguration
    jqPathExpressions:
    - .webhooks[]?.clientConfig.caBundle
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

- [ ] **Step 7: Group Istio charts in `renovate.json` and gate Mergify auto-queue**

Add these objects to the `packageRules` array (valid JSON; maintain trailing commas):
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
    },
    {
      "description": "Istio patch chart updates — eligible for Mergify auto-queue",
      "matchManagers": ["argocd"],
      "matchFileNames": [
        "application.istio-base.yaml",
        "application.istiod.yaml",
        "application.istio-cni.yaml",
        "application.istio-ztunnel.yaml"
      ],
      "matchUpdateTypes": ["patch"],
      "labels": ["istio-patch"]
    },
    {
      "description": "Istio minor/major chart updates — require human review (excluded from Mergify queue)",
      "matchManagers": ["argocd"],
      "matchFileNames": [
        "application.istio-base.yaml",
        "application.istiod.yaml",
        "application.istio-cni.yaml",
        "application.istio-ztunnel.yaml"
      ],
      "matchUpdateTypes": ["minor", "major"],
      "labels": ["istio-minor"]
    }
```
In `.mergify.yml`, add a condition to the existing `queue renovate pull requests` rule (alongside the VectorChord exclusions):
```yaml
      # Istio minor/major chart bumps need a human; patch bumps auto-queue.
      - -label=istio-minor
```
A grouped PR containing any minor/major Istio update gets the `istio-minor` label and is excluded; a patch-only PR carries only `istio-patch` and remains queueable.

- [ ] **Step 8: Stage explicit paths, validate manifests, and assert pinned policy values**

Run:
```bash
git add namespace.istio.yaml application.istio-base.yaml application.istiod.yaml application.istio-cni.yaml application.istio-ztunnel.yaml renovate.json .mergify.yml
git diff --cached --stat
sh .ci/validate.sh
sh .ci/validate-helm.sh
sh .ci/validate-pluto.sh
jq empty renovate.json
yq '.' .mergify.yml >/dev/null
test "$(yq -r '.spec.syncPolicy.automated.prune' application.istio-base.yaml)" = "false"
test "$(yq -r '.metadata.finalizers // [] | length' application.istio-base.yaml)" = "0"
test "$(yq -r '.spec.ignoreDifferences | length' application.istio-base.yaml)" = "1"
test "$(yq -r '.spec.ignoreDifferences | length' application.istiod.yaml)" = "2"
test "$(yq -r '.spec.ignoreDifferences[] | select(.kind == "MutatingWebhookConfiguration") | .jqPathExpressions[]' application.istiod.yaml)" = ".webhooks[]?.clientConfig.caBundle"
test "$(for f in application.istio-base.yaml application.istiod.yaml application.istio-cni.yaml application.istio-ztunnel.yaml; do yq -r '.spec.source.targetRevision' "$f"; done | sort -u)" = "1.32.2"
test "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"]' namespace.istio.yaml)" = "-11"
test "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"]' application.istio-base.yaml)" = "-10"
test "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"]' application.istiod.yaml)" = "-9"
test "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"]' application.istio-cni.yaml)" = "-8"
test "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"]' application.istio-ztunnel.yaml)" = "-7"
jq -e '.packageRules[] | select(.groupName == "istio") | (.matchManagers == ["argocd"]) and (.matchFileNames | length == 4)' renovate.json >/dev/null
jq -e '.packageRules[] | select(.matchUpdateTypes == ["patch"]) | .labels == ["istio-patch"]' renovate.json >/dev/null
jq -e '.packageRules[] | select(.matchUpdateTypes == ["minor", "major"]) | .labels == ["istio-minor"]' renovate.json >/dev/null
yq -r '.pull_request_rules[] | select(.name == "queue renovate pull requests") | .conditions[]' .mergify.yml | grep -qx -- '-label=istio-minor'
```
Expected: all validation scripts exit 0 (`All manifests valid`, all Helm applications rendered/validated, no removed APIs for target version); every `test` exits 0. Before trusting unattended patch upgrades, also validate the resolved Renovate config (`npx --yes renovate-config-validator renovate.json`, or a Renovate dry-run) and confirm a grouped Istio PR gets only `istio-patch` for patch updates and `istio-minor` for minor/major updates, so the Mergify queue condition excludes the latter.

- [ ] **Step 9: Commit and open PR 1**

```bash
git commit -m "feat(istio): deploy ambient control plane"
git push -u origin feat/istio-ambient
gh pr create --base main --head feat/istio-ambient \
  --title "feat(istio): deploy ambient control plane" \
  --body "Deploys Istio 1.32.2 ambient (base, istiod, cni, ztunnel) via ArgoCD Helm apps with nothing enrolled. Leaves Calico unchanged for now (no source-spoofing opt-in is active in 1.32.2), groups the four charts in Renovate, and excludes Istio minor/major bumps from Mergify auto-queue while keeping patch bumps queued. Spec: docs/superpowers/specs/2026-12-20-istio-ambient-design.md"
```
**Stop here** until the PR is merged and ArgoCD has synced the applications.

- [ ] **Step 10: Post-merge live verification (PR 1)**

Run and record output:
```bash
kubectl -n argocd get applications istio-base istiod istio-cni ztunnel
# Expected: all Synced/Healthy.
kubectl -n istio-system get deploy istiod
# Expected: 2/2 Ready.
kubectl -n istio-system get ds istio-cni-node ztunnel
# Expected: DESIRED 8 READY 8 AVAILABLE 8 for both (8 nodes).
kubectl get crd -o json | jq -r '.items[] | select(.metadata.name | endswith(".istio.io")) | .metadata.name' | sort > /tmp/istio-crds-live.txt
cat > /tmp/istio-crds-expected.txt <<'EOF'
trafficextensions.extensions.istio.io
wasmplugins.extensions.istio.io
destinationrules.networking.istio.io
envoyfilters.networking.istio.io
gateways.networking.istio.io
proxyconfigs.networking.istio.io
serviceentries.networking.istio.io
sidecars.networking.istio.io
virtualservices.networking.istio.io
workloadentries.networking.istio.io
workloadgroups.networking.istio.io
authorizationpolicies.security.istio.io
peerauthentications.security.istio.io
requestauthentications.security.istio.io
telemetries.telemetry.istio.io
EOF
sort -o /tmp/istio-crds-expected.txt /tmp/istio-crds-expected.txt
diff -u /tmp/istio-crds-expected.txt /tmp/istio-crds-live.txt
# Expected: exact 15 base-chart CRDs, no diff.
kubectl get crd -o json | jq -e '[.items[] | select(.metadata.name | endswith(".istio.io")) | select(([.status.conditions[]? | select(.type == "Established") | .status][0] // "") == "True")] | length == 15' >/dev/null
# Expected: exit 0; all 15 Istio CRDs Established=True.
kubectl get crd authorizationpolicies.security.istio.io -o json | jq -e '.spec.versions[] | select(.name == "v1") | .served == true' >/dev/null
# Expected: exit 0; security.istio.io/v1 AuthorizationPolicy is served.
kubectl get pods -A -l istio.io/dataplane-mode=ambient --no-headers | wc -l
# Expected: 0 (nothing enrolled).
kubectl get ns -l istio.io/dataplane-mode=ambient --no-headers | wc -l
# Expected: 0
kubectl get httpproxy -A -o json | jq -r '.items[] | [.metadata.namespace, .metadata.name, ([.status.conditions[]? | select(.type == "Valid") | .status][0] // "Unknown")] | @tsv' | sort > /tmp/httpproxy-after-pr1.txt
diff -u /tmp/httpproxy-before-pr1.txt /tmp/httpproxy-after-pr1.txt
# Expected: no diff; all Valid statuses True.
kubectl get validatingwebhookconfiguration istiod-default-validator -o jsonpath='{.webhooks[0].failurePolicy}{" "}{.webhooks[0].clientConfig.caBundle}' | awk '{print $1, length($2)}'
# Expected: Fail <non-zero caBundle length>
kubectl get validatingwebhookconfiguration istio-validator-istio-system -o jsonpath='{.webhooks[0].failurePolicy}{" "}{.webhooks[0].clientConfig.caBundle}' | awk '{print $1, length($2)}'
# Expected: Fail <non-zero caBundle length>
kubectl get mutatingwebhookconfiguration istio-sidecar-injector -o jsonpath='{.webhooks[0].clientConfig.caBundle}' | awk '{print length($0)}'
# Expected: non-zero caBundle length
sleep 600
kubectl -n argocd get applications istio-base istiod istio-cni ztunnel
# Expected: still all Synced/Healthy after 10 minutes (ignoreDifferences prevent webhook drift).
kubectl get validatingwebhookconfiguration istiod-default-validator -o jsonpath='{.webhooks[0].failurePolicy}'; echo
# Expected: Fail
kubectl -n istio-system logs -l k8s-app=istio-cni-node --all-pods=true --max-log-requests=8 --tail=100 | grep -Ei 'error|fatal|panic' || true
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --tail=100 | grep -Ei 'error|fatal|panic' || true
# Expected: no crash/error loop on any CNI or ztunnel pod; inspect matches if any.
kubectl apply -f - <<'EOF'
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: cni-smoke
  namespace: default
  labels:
    app: cni-smoke
spec:
  selector:
    matchLabels:
      app: cni-smoke
  template:
    metadata:
      labels:
        app: cni-smoke
    spec:
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 0
      tolerations:
      - operator: Exists
      containers:
      - name: smoke
        image: registry.apps.nickv.me/library/busybox:1.38.0
        env:
        - name: NODE_NAME
          valueFrom:
            fieldRef:
              fieldPath: spec.nodeName
        command:
        - sh
        - -c
        - 'if wget -T 5 -qO- http://selfoss.default.svc.cluster.local/ >/dev/null; then echo "CNI_OK $NODE_NAME"; else echo "CNI_FAIL $NODE_NAME"; fi; sleep 60'
EOF
kubectl -n default rollout status ds/cni-smoke --timeout=90s
sleep 10
kubectl -n default logs -l app=cni-smoke --all-pods=true --max-log-requests=8 --tail=5 > /tmp/cni-smoke.log
cat /tmp/cni-smoke.log
# Expected: 8 CNI_OK lines (one per node, including tainted control-plane nodes), no CNI_FAIL.
kubectl -n default delete ds cni-smoke --wait=true
# The smoke DaemonSet uses a unique label matching no Service or NetworkPolicy selector,
# tolerates all taints, and selfoss has no NetworkPolicy; 8/8 nodes prove fresh pod
# creation, DNS, and HTTP on every node, not just one worker.
# Pre-enforcement caller inventory (repeat in Task 4 before authz enrollment and Task 7 with observed traffic):
rg -n 'python-envoy-authz|vikunja\.default|VIKUNJA_AUTH_OPENID|VIKUNJA_API_BASE|3456|5000|5001' --glob '*.yaml'
kubectl kustomize vendored/contour | rg -n 'python-envoy-authz|vikunja\.default|VIKUNJA_AUTH_OPENID|VIKUNJA_API_BASE|3456|5000|5001'
# Record actual callers; compare with the expected matrix in the design before enrollment.
curl -sk -o /dev/null -w '%{http_code}\n' --max-time 10 https://vikunja.apps.somemissing.info/
# Expected: 403 with x-envoy-response-flags: UAEX (expected python-envoy-authz denial; body {"error": "Unauthorized"}).
```
If CNI chain smoke fails, stop and revert PR 1; do not proceed to Task 2. Before treating smoke failures as CNI failures, verify the smoke pods are Running (not ImagePullBackOff/ErrImagePull for the busybox mirror tag); a missing mirror tag is not a CNI fault.

- [ ] **Step 11: Rollback reference (only if needed)**

Revert PR 1 only if no later phase is live (strict reverse order PR 6→5→4→3→2→1; unenroll all pods before removing CNI/ztunnel). Normal rollback is a Git revert; for an emergency manual teardown, disable root-app auto-sync/selfHeal first so the root app does not recreate deleted child Applications. Verify child Applications and pods are removed. `application.istio-base.yaml` has prune disabled and no ArgoCD finalizer, so its 15 CRDs, reader ServiceAccount, and `ValidatingWebhookConfiguration/istiod-default-validator` remain orphaned on Application deletion; after removing base/istiod, delete `istiod-default-validator` before deleting the namespace/CRDs and verify `kubectl get validatingwebhookconfiguration` shows no stale Istio webhook referencing a deleted service. Let `istio-cni-node` terminate gracefully; if any node retains a stale `istio-cni` entry in `/etc/cni/net.d/10-calico.conflist` or a missing `/opt/cni/bin/istio-cni`, remove only the `istio-cni` plugin entry (never the Calico plugin) before removing the binary by hand. Re-run the all-node CNI smoke test / confirm fresh pod creation, DNS, and HTTP on every node after rollback. Manually delete Istio CRDs only for a full uninstall after all enrollments are reverted.

---

### Task 2: Enroll Envoy DaemonSet only (PR 2)

**Files:**
- Modify: `vendored/contour/patch-envoy-daemonset.yaml`

**Interfaces:**
- Consumes: Task 1 apps/CRDs/ztunnel/cni; live Envoy ServiceAccount `projectcontour/envoy`.
- Produces: ambient label and Alpha `ambient.istio.io/bypass-inbound-capture: "true"` annotation on the Envoy DaemonSet pod template. No ServiceAccount or NetworkPolicy changes. Task 3 enrolls Vikunja while authz remains unmeshed; Task 5 enrolls authz.

**Scope note:** enroll only Envoy. `python-envoy-authz`, Vikunja, the Contour controller, OTel collectors, and all other pods stay unmeshed. Keeping authz unmeshed preserves Calico's `5000`/`5001` port-level separation while Envoy begins using ambient outbound.

- [ ] **Step 1: Create branch from latest `origin/main` (after PR 1 merged and verified)**

```bash
git fetch origin
git switch -c feat/istio-enroll-envoy origin/main
test -f docs/superpowers/specs/2026-12-20-istio-ambient-design.md
```

- [ ] **Step 2: Edit `vendored/contour/patch-envoy-daemonset.yaml`**

Add the pod-template metadata labels and annotation under `spec.template` before `spec`:
```yaml
  template:
    metadata:
      labels:
        istio.io/dataplane-mode: ambient
      annotations:
        ambient.istio.io/bypass-inbound-capture: "true"
    spec:
```
The existing strategic merge patch fields (updateStrategy, securityContext, containers, initContainers) remain unchanged. The annotation is Istio Alpha but is the documented boundary-ingress use case: external `envoy-lb` inbound bypasses ztunnel (outside Istio mTLS); outbound to enrolled destinations uses ztunnel/HBONE with SA `envoy`, while unmeshed destinations pass through until they are enrolled.

- [ ] **Step 3: Stage the explicit path, validate, and assert Envoy template values**

```bash
git add vendored/contour/patch-envoy-daemonset.yaml
git diff --cached --stat
sh .ci/validate.sh
sh .ci/validate-pluto.sh
test "$(kubectl kustomize vendored/contour | yq -r 'select(.kind == "DaemonSet" and .metadata.name == "envoy") | .spec.template.metadata.labels["istio.io/dataplane-mode"]')" = "ambient"
test "$(kubectl kustomize vendored/contour | yq -r 'select(.kind == "DaemonSet" and .metadata.name == "envoy") | .spec.template.metadata.annotations["ambient.istio.io/bypass-inbound-capture"]')" = "true"
test "$(kubectl kustomize vendored/contour | yq -r 'select(.kind == "DaemonSet" and .metadata.name == "envoy") | .spec.updateStrategy.rollingUpdate.maxUnavailable')" = "0"
```
Expected: validation scripts pass; assertions exit 0.

- [ ] **Step 4: Commit and open PR 2**

```bash
git commit -m "feat(istio): enroll Envoy DaemonSet in ambient mode"
git push -u origin feat/istio-enroll-envoy
gh pr create --base main --head feat/istio-enroll-envoy \
  --title "feat(istio): enroll Envoy DaemonSet in ambient mode" \
  --body "Enrolls only the Envoy DaemonSet pods in ambient mode and sets the Alpha ambient.istio.io/bypass-inbound-capture annotation so external envoy-lb inbound bypasses ztunnel while Envoy outbound to enrolled destinations remains ambient. Authz and Vikunja stay unmeshed; no AuthorizationPolicy is added yet. Spec: docs/superpowers/specs/2026-12-20-istio-ambient-design.md"
```
**Stop here** until PR 2 is merged and ArgoCD has synced.

- [ ] **Step 5: Post-merge live verification (PR 2)**

```bash
kubectl -n argocd get application contour
# Expected: Synced/Healthy.
kubectl -n projectcontour get ds envoy
# Expected: all desired Envoy pods ready (currently 5 on workers); rollout maxUnavailable 0.
kubectl -n projectcontour get pods -l 'istio.io/dataplane-mode=ambient' -o wide
# Expected: all Envoy pods present and Ready; no authz/Vikunja/other pods.
kubectl -n projectcontour get ds envoy -o jsonpath='{.spec.template.metadata.annotations.ambient\.istio\.io/bypass-inbound-capture}'; echo
# Expected: true
kubectl -n projectcontour get pods -l app=envoy -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.metadata.annotations.ambient\.istio\.io/bypass-inbound-capture}{" "}{.metadata.labels.istio\.io/dataplane-mode}{"\n"}{end}'
# Expected: every Envoy pod has annotation true and label ambient.
kubectl -n projectcontour get deploy python-envoy-authz -o json | jq -r '.spec.template.spec.serviceAccountName // "default"'
# Expected: default (authz is still unmeshed).
kubectl -n projectcontour get pods -l app=python-envoy-authz -o json | jq -r '.items[] | [.metadata.name, (.spec.serviceAccountName // "default"), (.metadata.labels["istio.io/dataplane-mode"] // "none")] | @tsv'
# Expected: both authz pods have default SA and no ambient label.
kubectl -n default get pods -l app.kubernetes.io/name=vikunja -o json | jq -r '.items[] | [.metadata.name, (.spec.serviceAccountName // "default"), (.metadata.labels["istio.io/dataplane-mode"] // "none")] | @tsv'
# Expected: Vikunja pod has default SA and no ambient label.
test "$(kubectl -n projectcontour get networkpolicy python-envoy-authz -o json | jq -r '[.spec.ingress[].ports[]?.port] | sort | join(",")')" = "5000,5001"
# Expected: exit 0; NetworkPolicy still has only 5000/5001, no 15008 (authz unmeshed).
test "$(kubectl get authorizationpolicy -A -o json | jq '.items | length')" = "0"
# Expected: exit 0; no AuthorizationPolicy yet. (Historical: #1833/#1835 later
# added the mesh-wide default deny, envoy-allow-all, and the workload ALLOW
# policies, so this count no longer holds on the current cluster.)
kubectl -n projectcontour get pods -l app=envoy -o json | jq -r '.items[] | [.metadata.name, (.metadata.annotations["cni.projectcalico.org/allowedSourcePrefixes"] // "none")] | @tsv'
# Expected initially: no allowedSourcePrefixes annotation (Istio 1.32.2 adds none).
# Do not add a broad 0.0.0.0/0 annotation; if RPF actually drops traffic, add
# workloadSourceSpoofing: Any AND the narrow 192.168.224.0/20 annotation together.
kubectl -n projectcontour logs -l app=envoy --all-pods=true --all-containers=true --max-log-requests=10 --tail=50
# Expected: no sustained errors on any Envoy pod.
# Prove the Envoy workload is HBONE-enrolled; never print the full config dump (it includes certificates).
ZTUNNEL=$(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
kubectl -n istio-system port-forward "pod/$ZTUNNEL" 15000:15000 >/tmp/ztunnel-portforward.log 2>&1 &
PF_PID=$!
sleep 1
curl -fsS http://127.0.0.1:15000/config_dump | jq -r '.workloads[] | select(.namespace == "projectcontour" and .serviceAccount == "envoy") | [.name, .serviceAccount, .protocol] | @tsv'
# Expected: 5 envoy rows, all protocol HBONE. One ztunnel dump serializes the cluster-wide workload store; if rows are missing, repeat on the ztunnel pod on each node hosting an Envoy pod before concluding enrollment failed.
curl -fsS http://127.0.0.1:15000/config_dump | jq -r '.workloads[] | select(.namespace == "projectcontour" and .serviceAccount == "python-envoy-authz" and .protocol == "HBONE") | .name'
# Expected: no output (authz is still unmeshed).
kill "$PF_PID"; wait "$PF_PID" 2>/dev/null || true
kubectl get httpproxy -A -o json | jq -r '.items[] | [.metadata.namespace, .metadata.name, ([.status.conditions[]? | select(.type == "Valid") | .status][0] // "Unknown")] | @tsv' | sort
# Expected: all Valid True.
curl -sk -o /dev/null -w '%{http_code}\n' --max-time 10 https://vikunja.apps.somemissing.info/
# Expected: 403 with x-envoy-response-flags: UAEX (expected ext_authz denial; Envoy->authz is still unmeshed/plaintext here; reachability only).
# Set CLIENT_CERT/CLIENT_KEY to a valid homelab client certificate/key without printing them.
curl -sk --cert "$CLIENT_CERT" --key "$CLIENT_KEY" -o /dev/null -w '%{http_code}\n' --max-time 15 https://sleep.apps.somemissing.info/
# Expected: normal app HTTP status (e.g. 200, not 403/503/timeout), proving
# Envoy can reach sleep-web:8080 through its Calico NetworkPolicy.
kubectl -n istio-system get ds ztunnel
# Expected: 8/8 Ready.
kubectl -n istio-system top pods -l app=ztunnel
# Expected: ztunnel CPU/memory observed during a large transfer/websocket through
# Envoy; no restarts or sustained throttling; record values.
```
Also verify with a valid homelab client certificate that a Contour mTLS route returns normal content and Vikunja OIDC login still works (Vikunja is unmeshed and Envoy→authz is plaintext in this PR, so neither is HBONE evidence; the Envoy ztunnel workload rows above are the HBONE evidence). Contour xDS on `8001` and tracing should continue without errors in Envoy/Contour logs.

- [ ] **Step 6: Rollback reference**

Revert PR 2 only in strict reverse order (after PR 6→5→4→3 are reverted). Remove the Envoy ambient label and bypass annotation and wait for the Envoy DaemonSet rollout (`maxUnavailable: 0`) to finish with unenrolled pods; no ServiceAccount or NetworkPolicy changes were made. Confirm all 5 Envoy pods are Ready and external traffic still works. Do not revert PR 2 while any later phase is live.

---

### Task 3: Enroll Vikunja pods (PR 3)

**Files:**
- Modify: `vikunja.yaml`
- Modify: `application.vikunja.yaml`

**Interfaces:**
- Consumes: Task 1 ambient data plane; Task 2 Envoy enrollment (Envoy is ambient, authz remains unmeshed).
- Produces: `ServiceAccount/default/vikunja`; ambient label and `serviceAccountName: vikunja` on the Vikunja Deployment pod; Vikunja NetworkPolicy with `15008` added to its existing Envoy/authz source rule plus link-local probe rule. Task 5 references `default/vikunja`. No `AuthorizationPolicy` is added yet; Task 6 adds it after both callers are enrolled. (Historical: the NetworkPolicy steps below were later superseded — #1835 removed the Vikunja NetworkPolicy entirely once every caller was meshed, and #1833 added the mesh-wide default deny; keep the historical steps as the audit trail.)

**Scope note:** Envoy is already ambient; `python-envoy-authz` stays unmeshed, so Calico still enforces `5000` for Envoy and `5001` for Vikunja. Do not add an `AuthorizationPolicy` or enroll authz in this PR.

- [ ] **Step 1: Create branch from latest `origin/main` (after PR 2 merged)**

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
Update the NetworkPolicy comment that says kubelet probes rely on Calico's node allowance to explain the ambient allowances: include TCP `15008` on the existing Envoy/authz source rule and allow link-local `169.254.7.127/32` for probes. Make `NetworkPolicy/vikunja` `spec.ingress` match this (keep the existing 3456 rule and add 15008 to its ports; add the separate link-local rule):
```yaml
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: projectcontour
          podSelector:
            matchLabels:
              app: envoy
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: projectcontour
          podSelector:
            matchLabels:
              app: python-envoy-authz
      ports:
        - protocol: TCP
          port: 3456
        - protocol: TCP
          port: 15008
    - from:
        - ipBlock:
            cidr: 169.254.7.127/32
```
Do not add a `from`-less `15008` rule.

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

- [ ] **Step 4: Stage explicit paths, validate, and assert SA/labels/NetworkPolicy/chart values**

```bash
git add vikunja.yaml application.vikunja.yaml
git diff --cached --stat
sh .ci/validate.sh
sh .ci/validate-helm.sh
sh .ci/validate-pluto.sh
test "$(yq -r 'select(.kind == "ServiceAccount" and .metadata.name == "vikunja") | .metadata.namespace' vikunja.yaml)" = "default"
test "$(yq -r 'select(.kind == "NetworkPolicy") | .spec.ingress[] | select(.from[]?.podSelector.matchLabels.app == "envoy") | [.ports[].port] | sort | join(",")' vikunja.yaml)" = "3456,15008"
test "$(yq -r 'select(.kind == "NetworkPolicy") | .spec.ingress[] | select(.from[]?.podSelector.matchLabels.app == "python-envoy-authz") | [.ports[].port] | sort | join(",")' vikunja.yaml)" = "3456,15008"
test "$(yq -r 'select(.kind == "NetworkPolicy") | [.spec.ingress[] | select((.from // []) | length == 0)] | length' vikunja.yaml)" = "0"
test "$(yq -r 'select(.kind == "NetworkPolicy") | .spec.ingress[] | .from[]? | select(.ipBlock.cidr != null) | .ipBlock.cidr' vikunja.yaml)" = "169.254.7.127/32"
test "$(yq -r '.spec.source.helm.valuesObject.vikunja.podLabels["istio.io/dataplane-mode"]' application.vikunja.yaml)" = "ambient"
test "$(yq -r '.spec.source.helm.valuesObject.vikunja.serviceAccount.name' application.vikunja.yaml)" = "vikunja"
test "$(yq -r '.spec.source.helm.valuesObject.vikunja.serviceAccount.create' application.vikunja.yaml)" = "false"
test "$(yq -r '.spec.source.helm.valuesObject.vikunja.automountServiceAccountToken' application.vikunja.yaml)" = "false"
```
Expected: all validators and assertions pass.

- [ ] **Step 5: Commit and open PR 3**

```bash
git commit -m "feat(istio): enroll Vikunja pod in ambient mode"
git push -u origin feat/istio-enroll-vikunja
gh pr create --base main --head feat/istio-enroll-vikunja \
  --title "feat(istio): enroll Vikunja pod in ambient mode" \
  --body "Enrolls the Vikunja pod in ambient mode with dedicated ServiceAccount default/vikunja and adds HBONE 15008 / link-local probe allowances to its NetworkPolicy. Authz remains unmeshed so Calico still enforces the 5000/5001 split; no AuthorizationPolicy is added yet. Spec: docs/superpowers/specs/2026-12-20-istio-ambient-design.md"
```
**Stop here** until PR 3 is merged and ArgoCD has synced.

- [ ] **Step 6: Post-merge live verification (PR 3)**

```bash
kubectl -n default get sa vikunja
kubectl -n default get pods -l app.kubernetes.io/name=vikunja -o json | jq -r '.items[] | [.metadata.name, .spec.serviceAccountName, (.metadata.labels["istio.io/dataplane-mode"] // "none"), (.spec.automountServiceAccountToken // "defaulted")] | @tsv'
# Expected: pod Ready, SA vikunja, AMBIENT ambient, AUTOMOUNT false.
kubectl -n default get networkpolicy vikunja -o yaml
# Expected: Envoy/authz rule ports 3456+15008 (no open 15008 rule) plus 169.254.7.127/32 rule.
kubectl -n default logs deploy/vikunja --tail=100
# Expected: no DB/startup errors; readiness/liveness probes passing.
kubectl -n default get pods -l app.kubernetes.io/name=vikunja -o json | jq -r '.items[] | [.metadata.name, (.metadata.annotations["cni.projectcalico.org/allowedSourcePrefixes"] // "none")] | @tsv'
# Expected initially: no allowedSourcePrefixes annotation; if RPF actually drops traffic, add the Felix gate and narrow annotation together (see Calico source spoofing note).
kubectl -n projectcontour get pods -l app=envoy -o json | jq -r '.items[] | [.metadata.name, (.metadata.annotations["cni.projectcalico.org/allowedSourcePrefixes"] // "none")] | @tsv'
# Expected initially: no allowedSourcePrefixes annotation.
curl -sk -o /dev/null -w '%{http_code}\n' --max-time 10 https://vikunja.apps.somemissing.info/
# Expected: 403 with x-envoy-response-flags: UAEX (expected ext_authz denial; Envoy->authz path works while authz is unmeshed, not 401/502/timeout).
# Set CLIENT_CERT/CLIENT_KEY to a valid homelab client certificate/key without printing them.
curl -sk --cert "$CLIENT_CERT" --key "$CLIENT_KEY" -o /dev/null -w '%{http_code}\n' --max-time 15 https://vikunja.apps.somemissing.info/api/v1/info
# Expected: normal HTTP response (e.g. 200); this request goes Envoy -> Vikunja over ambient.
kubectl -n projectcontour get networkpolicy python-envoy-authz -o json | jq -e '([.spec.ingress[].ports[]?.port] | sort) == [5000,5001]' >/dev/null
# Expected: exit 0; authz NetworkPolicy is unchanged and authz remains unmeshed,
# so Calico still enforces Envoy:5000 and Vikunja:5001 port separation.
kubectl -n projectcontour get pods -l app=python-envoy-authz -o json | jq -r '.items[] | [.metadata.name, (.metadata.labels["istio.io/dataplane-mode"] // "none")] | @tsv'
# Expected: no ambient label on authz pods.
# Prove Vikunja is HBONE-enrolled and Envoy -> Vikunja traffic uses HBONE port 3456.
ZTUNNEL=$(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
kubectl -n istio-system port-forward "pod/$ZTUNNEL" 15000:15000 >/tmp/ztunnel-portforward.log 2>&1 &
PF_PID=$!
sleep 1
curl -fsS http://127.0.0.1:15000/config_dump | jq -r '.workloads[] | select(.namespace == "default" and .serviceAccount == "vikunja") | [.name, .serviceAccount, .protocol] | @tsv'
# Expected: Vikunja pod row with protocol HBONE.
curl -fsS http://127.0.0.1:15000/config_dump | jq -r '.workloads[] | select(.namespace == "projectcontour" and .serviceAccount == "python-envoy-authz" and .protocol == "HBONE") | .name'
# Expected: no output (authz still unmeshed).
kill "$PF_PID"; wait "$PF_PID" 2>/dev/null || true
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=5m --tail=500 | grep -E 'src[.]identity="spiffe://cluster[.]local/ns/projectcontour/sa/envoy"|dst[.]identity="spiffe://cluster[.]local/ns/default/sa/vikunja"' | grep -E 'dst[.]hbone_addr=[^ ]*:3456'
# Expected: Envoy -> Vikunja access-log lines with identities and port 3456.
# ztunnel logfmt quotes identity fields and leaves dst.hbone_addr unquoted; these
# patterns match one real line and prove the identity/port, not just HTTP reachability.
```
Also verify with a valid homelab client certificate that Vikunja loads over Contour and that OIDC login/federation works (authz is still unmeshed, so authz→Vikunja and Vikunja→authz are plaintext and Calico permits `3456`/`5001`). Verify Postgres connectivity with an authenticated, DB-backed Vikunja API call (e.g. `/api/v1/projects` with a user token); `/api/v1/info` alone is not proof of Postgres connectivity (`verify-full` TLS). Other routes such as `sleep.apps.somemissing.info` with a valid client certificate should remain healthy, and `kubectl -n istio-system get ds ztunnel` should stay 8/8 Ready.

- [ ] **Step 7: Rollback reference**

Revert PR 3 only after PR 6→5→4 are reverted (strict reverse order; PR 6 is the Vikunja policy, PR 4 is the inert authz policy). Remove Vikunja's ambient label and dedicated SA reference first and wait for the replacement pod to be Ready and out of mesh; then remove the `15008`/link-local NetworkPolicy additions; then delete the `vikunja` SA after the rollout. Vikunja returns to the default SA and the original NetworkPolicy. Do not revert PR 3 while later policies are live.

---

### Task 4: Pre-stage python-envoy-authz AuthorizationPolicy (PR 4)

**Files:**
- Create: `istio-authorizationpolicy-python-envoy-authz.yaml`

**Interfaces:**
- Consumes: Envoy SA `projectcontour/envoy` from Task 2 and Vikunja SA `default/vikunja` from Task 3 (both enrolled).
- Produces: `AuthorizationPolicy/python-envoy-authz-allow` in `projectcontour`, inert while authz is unmeshed; Task 5 enrolls authz so the policy becomes active immediately.

**Scope note:** authz is not ambient yet. This PR only creates the complete ALLOW policy with both peer rules; it must not change `python-envoy-authz.yaml` or enroll authz.

- [ ] **Step 1: Create branch from latest `origin/main` (after PR 3 merged)**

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
test "$(yq -r '.spec.rules | length' istio-authorizationpolicy-python-envoy-authz.yaml)" = "2"
test "$(yq -r '.spec.rules[] | select(.from[].source.principals[] == "cluster.local/ns/projectcontour/sa/envoy") | .to[].operation.ports | join(",")' istio-authorizationpolicy-python-envoy-authz.yaml)" = "5000"
test "$(yq -r '.spec.rules[] | select(.from[].source.principals[] == "cluster.local/ns/default/sa/vikunja") | .to[].operation.ports | join(",")' istio-authorizationpolicy-python-envoy-authz.yaml)" = "5001"
```
Expected: validators and assertions pass; exact principal-to-port tuples are checked, not independently sorted lists.

- [ ] **Step 4: Commit and open PR 4**

```bash
git commit -m "feat(istio): pre-stage python-envoy-authz AuthorizationPolicy"
git push -u origin feat/istio-authz-policy
gh pr create --base main --head feat/istio-authz-policy \
  --title "feat(istio): pre-stage python-envoy-authz AuthorizationPolicy" \
  --body "Pre-stages the complete L4 AuthorizationPolicy allowing only projectcontour/envoy on port 5000 and default/vikunja on port 5001. Authz is still unmeshed, so the policy is inert; the next PR enrolls authz with both sources already meshed, activating the policy immediately. Spec: docs/superpowers/specs/2026-12-20-istio-ambient-design.md"
```
**Stop here** until PR 4 is merged and ArgoCD has synced.

- [ ] **Step 5: Post-merge verification (PR 4)**

```bash
kubectl -n projectcontour get authorizationpolicy python-envoy-authz-allow -o yaml
# Expected: present with both peer rules; ArgoCD Synced/Healthy.
kubectl -n projectcontour get pods -l app=python-envoy-authz -o json | jq -r '.items[] | [.metadata.name, (.spec.serviceAccountName // "default"), (.metadata.labels["istio.io/dataplane-mode"] // "none")] | @tsv'
# Expected: both authz pods default SA, no ambient label; policy is inert.
curl -sk -o /dev/null -w '%{http_code}\n' --max-time 10 https://vikunja.apps.somemissing.info/
# Expected: 403 with x-envoy-response-flags: UAEX unchanged.
# Set CLIENT_CERT/CLIENT_KEY to a valid homelab client certificate/key without printing them.
curl -sk --cert "$CLIENT_CERT" --key "$CLIENT_KEY" -o /dev/null -w '%{http_code}\n' --max-time 15 https://vikunja.apps.somemissing.info/api/v1/info
# Expected: normal HTTP response unchanged; verify OIDC login and DB-backed API also still work.
kubectl -n projectcontour get pods -l app=python-envoy-authz -o wide
# Expected: authz pods still Running/Ready, unmeshed.
ZTUNNEL=$(kubectl -n istio-system get pods -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
kubectl -n istio-system port-forward "pod/$ZTUNNEL" 15000:15000 >/tmp/ztunnel-portforward.log 2>&1 &
PF_PID=$!
sleep 1
curl -fsS http://127.0.0.1:15000/config_dump | jq -r '.workloads[] | select(.namespace == "projectcontour" and .serviceAccount == "python-envoy-authz" and .protocol == "HBONE") | .name'
# Expected: no output (authz still unmeshed; pre-staged policy is inert).
kill "$PF_PID"; wait "$PF_PID" 2>/dev/null || true
```
Repeat the caller inventory before enrolling authz; if any unexpected caller uses authz `:5000` or `:5001`, stop and resolve it before Task 5:
```bash
rg -n 'python-envoy-authz|vikunja\.default|VIKUNJA_AUTH_OPENID|VIKUNJA_API_BASE|3456|5000|5001' --glob '*.yaml'
kubectl kustomize vendored/contour | rg -n 'python-envoy-authz|vikunja\.default|VIKUNJA_AUTH_OPENID|VIKUNJA_API_BASE|3456|5000|5001'
```
Expected: only Envoy→authz:5000 and Vikunja→authz:5001 callers at this stage (plus unrelated docs/comments); record the actual output.

- [ ] **Step 6: Rollback reference**

Revert PR 4 only after PR 5 is reverted (strict reverse order). While authz is unmeshed the revert is a no-op. Under the live mesh-wide default deny (`istio-system/allow-nothing`), removing this sole ALLOW policy while ambient authz is live denies all captured authz inbound traffic (fail-closed), not default-allow; unmesh authz (remove the ambient label and roll out) before deleting the policy — removing `allow-nothing` itself is what restores default-allow (security relaxation).

---

### Task 5: Enroll python-envoy-authz pods (PR 5)

**Files:**
- Modify: `python-envoy-authz.yaml`

**Interfaces:**
- Consumes: Task 1 ambient data plane; Task 2 Envoy SA `projectcontour/envoy`; Task 3 Vikunja SA `default/vikunja`; Task 4 `AuthorizationPolicy/python-envoy-authz-allow`.
- Produces: `ServiceAccount/projectcontour/python-envoy-authz`; ambient label and `serviceAccountName: python-envoy-authz` on the authz Deployment pod; authz NetworkPolicy with `15008` added to both existing source-specific rules plus link-local probe rule; activates the pre-staged authz ALLOW policy immediately. (Historical: the NetworkPolicy steps below were later superseded — #1835 removed the authz NetworkPolicy entirely once every caller was meshed; keep the historical steps as the audit trail.)

**Scope note:** both sources are already enrolled and the complete policy is staged. Do not modify the policy file in this PR; only enroll authz and update its ServiceAccount/NetworkPolicy.

- [ ] **Step 1: Create branch from latest `origin/main` (after PR 4 merged)**

```bash
git fetch origin
git switch -c feat/istio-enroll-authz origin/main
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
# Egress stays unrestricted. Ambient HBONE is tunneled over TCP 15008; add 15008
# to each existing source-specific rule instead of opening it to all sources.
# Kubelet probes are SNATed to 169.254.7.127, so allow that link-local address too.
```
Change `NetworkPolicy/python-envoy-authz` `spec.ingress` so the existing Envoy and Vikunja rules each also allow `15008`, and append the link-local probe rule:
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
          port: 5000
        - protocol: TCP
          port: 15008
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: default
          podSelector:
            matchLabels:
              app.kubernetes.io/name: vikunja
              app.kubernetes.io/instance: vikunja
      ports:
        - protocol: TCP
          port: 5001
        - protocol: TCP
          port: 15008
    - from:
        - ipBlock:
            cidr: 169.254.7.127/32
```
Do not add a rule port `15008` without `from` selectors.

- [ ] **Step 3: Stage explicit path, validate, and assert pod/NetworkPolicy values**

```bash
git add python-envoy-authz.yaml
git diff --cached --stat
sh .ci/validate.sh
sh .ci/validate-pluto.sh
test "$(yq -r 'select(.kind == "ServiceAccount" and .metadata.name == "python-envoy-authz") | .metadata.namespace' python-envoy-authz.yaml)" = "projectcontour"
test "$(yq -r 'select(.kind == "Deployment" and .metadata.name == "python-envoy-authz") | .spec.template.spec.serviceAccountName' python-envoy-authz.yaml)" = "python-envoy-authz"
test "$(yq -r 'select(.kind == "Deployment" and .metadata.name == "python-envoy-authz") | .spec.template.spec.automountServiceAccountToken' python-envoy-authz.yaml)" = "false"
test "$(yq -r 'select(.kind == "Deployment" and .metadata.name == "python-envoy-authz") | .spec.template.metadata.labels["istio.io/dataplane-mode"]' python-envoy-authz.yaml)" = "ambient"
test "$(yq -r 'select(.kind == "NetworkPolicy") | .spec.ingress[] | select(.from[]?.podSelector.matchLabels.app == "envoy") | [.ports[].port] | sort | join(",")' python-envoy-authz.yaml)" = "5000,15008"
test "$(yq -r 'select(.kind == "NetworkPolicy") | .spec.ingress[] | select(.from[]?.podSelector.matchLabels["app.kubernetes.io/name"] == "vikunja") | [.ports[].port] | sort | join(",")' python-envoy-authz.yaml)" = "5001,15008"
test "$(yq -r 'select(.kind == "NetworkPolicy") | [.spec.ingress[] | select((.from // []) | length == 0)] | length' python-envoy-authz.yaml)" = "0"
test "$(yq -r 'select(.kind == "NetworkPolicy") | .spec.ingress[] | .from[]? | select(.ipBlock.cidr != null) | .ipBlock.cidr' python-envoy-authz.yaml)" = "169.254.7.127/32"
```
Expected: validation scripts pass; assertions exit 0.

- [ ] **Step 4: Commit and open PR 5**

```bash
git commit -m "feat(istio): enroll python-envoy-authz pods in ambient mode"
git push -u origin feat/istio-enroll-authz
gh pr create --base main --head feat/istio-enroll-authz \
  --title "feat(istio): enroll python-envoy-authz pods in ambient mode" \
  --body "Enrolls python-envoy-authz in ambient mode with dedicated ServiceAccount projectcontour/python-envoy-authz and adds HBONE 15008 / link-local probe allowances to its NetworkPolicy. Both Envoy and Vikunja are already enrolled and the complete ALLOW policy from the previous PR is in place, so identity enforcement activates immediately with no missing-peer window. Spec: docs/superpowers/specs/2026-12-20-istio-ambient-design.md"
```
**Stop here** until PR 5 is merged and ArgoCD has synced.

- [ ] **Step 5: Post-merge positive verification (PR 5)**

```bash
kubectl -n projectcontour get sa python-envoy-authz
kubectl -n projectcontour get deploy python-envoy-authz
kubectl -n projectcontour get pods -l app=python-envoy-authz -o json | jq -r '.items[] | [.metadata.name, .spec.serviceAccountName, (.metadata.labels["istio.io/dataplane-mode"] // "none"), (.spec.automountServiceAccountToken // "defaulted")] | @tsv'
# Expected: both pods Ready, SA python-envoy-authz, ambient label, automount false.
kubectl -n projectcontour get networkpolicy python-envoy-authz -o yaml
# Expected: Envoy rule 5000+15008, Vikunja rule 5001+15008, and 169.254.7.127/32 rule; no open 15008 rule.
kubectl -n projectcontour get authorizationpolicy python-envoy-authz-allow -o yaml
# Expected: pre-staged policy present and now enforced against the ambient authz pods.
kubectl -n projectcontour get pods -l app=python-envoy-authz -o json | jq -r '.items[] | [.metadata.name, (.metadata.annotations["cni.projectcalico.org/allowedSourcePrefixes"] // "none")] | @tsv'
# Expected initially: no allowedSourcePrefixes annotation; if RPF actually drops traffic, add the Felix gate and narrow annotation together (see Calico source spoofing note).
kubectl -n projectcontour logs deployment/python-envoy-authz --all-pods=true --tail=50
kubectl -n projectcontour logs -l app=envoy --all-pods=true --all-containers=true --max-log-requests=10 --tail=50
# Expected: no sustained errors on any authz or Envoy pod.
curl -sk -o /dev/null -w '%{http_code}\n' --max-time 10 https://vikunja.apps.somemissing.info/
# Expected: 403 with x-envoy-response-flags: UAEX from ext_authz (not 401/502/timeout); reachability only. Prove HBONE identity below.
AUTHZ_IP=$(kubectl -n projectcontour get pods -l app=python-envoy-authz -o jsonpath='{.items[0].status.podIP}')
test -n "$AUTHZ_IP"
PROBE_IMAGE=$(kubectl -n projectcontour get deploy python-envoy-authz -o jsonpath='{.spec.template.spec.containers[?(@.name=="python-envoy-authz")].image}')
```
Positive Envoy→authz:5000 identity test (Job-owned ambient probe in `projectcontour` with Envoy labels/SA, same TLS gRPC protocol):
```bash
/tmp/istio-probe-job.sh authz-envoy-5000-allow projectcontour 'app=envoy,istio.io/dataplane-mode=ambient' envoy "$PROBE_IMAGE" "grpc_health_probe -addr=${AUTHZ_IP}:5000 -tls -tls-ca-cert=/var/lib/tls/ca.crt -tls-server-name=python-envoy-authz" true
# Expected: Job succeeded; grpc_health_probe exits 0.
```
Positive Vikunja→authz:5001 identity test (Job-owned ambient probe in `default` with SA `vikunja` and matching Calico-admitted Vikunja labels):
```bash
/tmp/istio-probe-job.sh authz-vikunja-5001-allow default 'app.kubernetes.io/name=vikunja,app.kubernetes.io/instance=vikunja,istio.io/dataplane-mode=ambient' vikunja curlimages/curl:8.11.1 'curl -sk --max-time 10 -o /dev/null -w "%{http_code}\n" https://python-envoy-authz.projectcontour:5001/healthz'
# Expected: Job succeeded and logs 200.
```
Positive authz→Vikunja identity test (both are now ambient; no Vikunja policy yet):
```bash
/tmp/istio-probe-job.sh authz-to-vikunja-allow projectcontour 'app=python-envoy-authz,istio.io/dataplane-mode=ambient' python-envoy-authz registry.apps.nickv.me/library/busybox:1.38.0 'wget -T 10 -qO- http://vikunja.default.svc.cluster.local/api/v1/info'
# Expected: Job succeeded and JSON version/info response.
```
Prove HBONE identity/ports from ztunnel logs (not just HTTP reachability):
```bash
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=5m --tail=500 | grep -E 'src[.]identity="spiffe://cluster[.]local/ns/projectcontour/sa/(envoy|python-envoy-authz)"|dst[.]identity="spiffe://cluster[.]local/ns/(projectcontour/sa/python-envoy-authz|default/sa/vikunja)"' | grep -E 'dst[.]hbone_addr=[^ ]*:(5000|5001|3456)'
# Expected: access-log lines for Envoy -> authz:5000, Vikunja -> authz:5001, and authz -> Vikunja:3456 with expected identities/directions (identities quoted, dst.hbone_addr unquoted in ztunnel logfmt).
```
Positive probe check after policy activation:
```bash
kubectl -n projectcontour rollout restart deployment/python-envoy-authz
kubectl -n projectcontour rollout status deployment/python-envoy-authz --timeout=120s
kubectl -n projectcontour get pods -l app=python-envoy-authz
# Expected: rollout succeeds, both new authz pods individually 1/1 Ready (Deployment 2/2); startup/liveness/readiness probes pass via the link-local allowance.
```
Also verify with a valid homelab client certificate that a Contour route and Vikunja OIDC login work end to end, that an authenticated DB-backed Vikunja API call (e.g. `/api/v1/projects` with a user token) succeeds, and that `kubectl get httpproxy -A` still shows all Valid True.

- [ ] **Step 6: Post-merge negative verification (PR 5)**

Run Job-owned probes with Calico-admitted labels matching the source NetworkPolicy selectors but the wrong SA/port or no ambient identity. Each Job has a never-ready readinessGate so it never joins Service endpoints. Same-protocol positive/negative probes use TLS gRPC on `:5000` via `grpc_health_probe`; ambient outbound accepts local TCP before the upstream policy check, so do not use `time_connect` as the policy signal. For the one `:5000` probe in namespace `default`, create a temporary Secret containing only the public CA cert (never the private key), use it, and delete it afterward:
```bash
AUTHZ_IP=$(kubectl -n projectcontour get pods -l app=python-envoy-authz -o jsonpath='{.items[0].status.podIP}')
test -n "$AUTHZ_IP"
PROBE_IMAGE=$(kubectl -n projectcontour get deploy python-envoy-authz -o jsonpath='{.spec.template.spec.containers[?(@.name=="python-envoy-authz")].image}')
kubectl -n projectcontour get secret python-envoy-authz-tls-cert -o jsonpath='{.data.ca\.crt}' | base64 -d > /tmp/istio-authz-ca.crt
kubectl -n default create secret generic istio-probe-authz-ca --from-file=ca.crt=/tmp/istio-authz-ca.crt
chmod 600 /tmp/istio-authz-ca.crt

# 1. Envoy-labeled default SA cannot reach authz:5000 (Calico admits 15008 via Envoy rule; wrong SA).
/tmp/istio-probe-job.sh authz-deny-default-5000 projectcontour 'app=envoy,istio.io/dataplane-mode=ambient' default "$PROBE_IMAGE" "grpc_health_probe -addr=${AUTHZ_IP}:5000 -tls -tls-ca-cert=/var/lib/tls/ca.crt -tls-server-name=python-envoy-authz" true
# Expected: Job failed; logs show gRPC/transport error, not health OK.

# 2. Vikunja-labeled default SA cannot reach authz:5001 (Calico admits 15008 via Vikunja rule; wrong SA).
/tmp/istio-probe-job.sh authz-deny-default-5001 default 'app.kubernetes.io/name=vikunja,app.kubernetes.io/instance=vikunja,istio.io/dataplane-mode=ambient' default curlimages/curl:8.11.1 'curl -sk --max-time 5 -o /dev/null -w "%{http_code}\n" https://python-envoy-authz.projectcontour:5001/healthz'
# Expected: Job failed/no 200.

# 3. Envoy SA cannot call port 5001 (only port 5000 is allowed).
/tmp/istio-probe-job.sh authz-deny-envoy-5001 projectcontour 'app=envoy,istio.io/dataplane-mode=ambient' envoy curlimages/curl:8.11.1 'curl -sk --max-time 5 -o /dev/null -w "%{http_code}\n" https://python-envoy-authz.projectcontour:5001/healthz'
# Expected: Job failed/no 200.

# 4. Vikunja SA cannot call port 5000 (direct pod IP 5000; same TLS gRPC probe, temp public CA secret).
/tmp/istio-probe-job.sh authz-deny-vikunja-5000 default 'app.kubernetes.io/name=vikunja,app.kubernetes.io/instance=vikunja,istio.io/dataplane-mode=ambient' vikunja "$PROBE_IMAGE" "grpc_health_probe -addr=${AUTHZ_IP}:5000 -tls -tls-ca-cert=/var/lib/tls/ca.crt -tls-server-name=python-envoy-authz" true istio-probe-authz-ca
# Expected: Job failed; logs show gRPC/transport error, not health OK.

# 5. Non-ambient/plaintext Envoy-labeled source cannot reach authz:5000 (Calico admits 5000 from Envoy; ALLOW rejects missing identity).
/tmp/istio-probe-job.sh authz-deny-plaintext-envoy projectcontour 'app=envoy' default "$PROBE_IMAGE" "grpc_health_probe -addr=${AUTHZ_IP}:5000 -tls -tls-ca-cert=/var/lib/tls/ca.crt -tls-server-name=python-envoy-authz" true
# Expected: Job failed; logs show gRPC/transport error, not health OK.

# 6. Non-ambient/plaintext Vikunja-labeled source cannot reach authz:5001 (Calico admits 5001 from Vikunja; ALLOW rejects missing identity).
/tmp/istio-probe-job.sh authz-deny-plaintext-vikunja default 'app.kubernetes.io/name=vikunja,app.kubernetes.io/instance=vikunja' default curlimages/curl:8.11.1 'curl -sk --max-time 5 -o /dev/null -w "%{http_code}\n" https://python-envoy-authz.projectcontour:5001/healthz'
# Expected: Job failed/no 200.

# Confirm destination ztunnel deny evidence for the negative probes; record identities/ports, not certificates.
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=5m --tail=500 | grep -E 'allow policies exist, but none allowed' || true
# Expected: destination-ztunnel policy-denial lines; inspect/record actual identities and ports.
# Record which layer denied each probe (ztunnel policy logs and any Calico evidence); do not claim
# Calico enforces the inner port for HBONE traffic unless the observed evidence confirms it.

# Cleanup the temporary public CA secret and local copy.
kubectl -n default delete secret istio-probe-authz-ca --ignore-not-found
rm -f /tmp/istio-authz-ca.crt
kubectl -n projectcontour get ds envoy
kubectl -n projectcontour get deploy python-envoy-authz
kubectl -n projectcontour get pods -l app=python-envoy-authz --no-headers | wc -l
# Expected: Envoy 5 Ready, authz Deployment 2/2, authz pod count 2; no probe pods adopted by production controllers.
```
If any negative test unexpectedly succeeds, stop and investigate before proceeding; do not remove the policy as a mitigation, because removing the sole ALLOW policy while authz is enrolled denies its captured inbound traffic (fail-closed) under the mesh-wide default deny. Verify probe Jobs are all deleted (`kubectl get jobs -A | grep authz- || true`) and production controller counts are unchanged.

- [ ] **Step 7: Rollback reference**

Revert PR 5 only after PR 6 is reverted (strict reverse order). Remove the authz ambient label and dedicated SA reference first and wait for both authz pods to roll out out of mesh (existing plaintext `5000`/`5001` Calico rules keep Envoy and Vikunja working; PR 4 policy becomes inert); then remove the `15008`/link-local NetworkPolicy additions (historical: #1835 later removed the authz NetworkPolicy entirely); then delete the `python-envoy-authz` SA after the rollout. Removing the policy itself once the workload is unmeshed is then a no-op for that workload; under the mesh-wide default deny, removing a sole ALLOW policy while the workload is still enrolled denies its captured inbound traffic (fail-closed), and removing `allow-nothing` is what restores default-allow (security relaxation).

---

### Task 6: Add Vikunja AuthorizationPolicy (PR 6)

**Files:**
- Create: `istio-authorizationpolicy-vikunja.yaml`

**Interfaces:**
- Consumes: Task 2 Envoy SA, Task 3 Vikunja SA + NetworkPolicy, Task 5 authz SA (all three workloads enrolled; both policies' callers ambient).
- Produces: `AuthorizationPolicy/vikunja-allow` in `default`, enforced immediately on the ambient Vikunja pod; allows only Envoy and authz principals on port 3456.

- [ ] **Step 1: Create branch from latest `origin/main` (after PR 5 merged)**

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
test "$(yq -r '.spec.rules | length' istio-authorizationpolicy-vikunja.yaml)" = "2"
test "$(yq -r '.spec.rules[] | select(.from[].source.principals[] == "cluster.local/ns/projectcontour/sa/envoy") | .to[].operation.ports | join(",")' istio-authorizationpolicy-vikunja.yaml)" = "3456"
test "$(yq -r '.spec.rules[] | select(.from[].source.principals[] == "cluster.local/ns/projectcontour/sa/python-envoy-authz") | .to[].operation.ports | join(",")' istio-authorizationpolicy-vikunja.yaml)" = "3456"
```
Expected: validation scripts exit 0; assertions exit 0.

- [ ] **Step 4: Commit and open PR 6**

```bash
git commit -m "feat(istio): add Vikunja ingress AuthorizationPolicy"
git push -u origin feat/istio-vikunja-policy
gh pr create --base main --head feat/istio-vikunja-policy \
  --title "feat(istio): add Vikunja ingress AuthorizationPolicy" \
  --body "Adds an ALLOW policy for Vikunja port 3456 limited to the existing Envoy and python-envoy-authz callers. Both callers are already enrolled in ambient mode, so the policy is enforced immediately. Spec: docs/superpowers/specs/2026-12-20-istio-ambient-design.md"
```
**Stop here** until PR 6 is merged and verified.

- [ ] **Step 5: Post-merge positive verification (PR 6)**

```bash
kubectl -n default get authorizationpolicy vikunja-allow -o yaml
# Expected: present with both callers/port 3456; ArgoCD Synced/Healthy.
kubectl -n default get pods -l app.kubernetes.io/name=vikunja -o wide
# Expected: Vikunja pod Running/Ready.
curl -sk -o /dev/null -w '%{http_code}\n' --max-time 10 https://vikunja.apps.somemissing.info/
# Expected: 403 with x-envoy-response-flags: UAEX from ext_authz (not 401/502/timeout).
# Set CLIENT_CERT/CLIENT_KEY to a valid homelab client certificate/key without printing them.
curl -sk --cert "$CLIENT_CERT" --key "$CLIENT_KEY" -o /dev/null -w '%{http_code}\n' --max-time 15 https://vikunja.apps.somemissing.info/api/v1/info
# Expected: normal HTTP response, proving Envoy -> Vikunja still works.
/tmp/istio-probe-job.sh vikunja-authz-allow projectcontour 'app=python-envoy-authz,istio.io/dataplane-mode=ambient' python-envoy-authz registry.apps.nickv.me/library/busybox:1.38.0 'wget -T 10 -qO- http://vikunja.default.svc.cluster.local/api/v1/info'
# Expected: Job succeeded and returns Vikunja info JSON.
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=5m --tail=500 | grep -E 'src[.]identity="spiffe://cluster[.]local/ns/projectcontour/sa/(envoy|python-envoy-authz)"|dst[.]identity="spiffe://cluster[.]local/ns/default/sa/vikunja"' | grep -E 'dst[.]hbone_addr=[^ ]*:3456'
# Expected: Envoy and authz identities to Vikunja identity on port 3456; record actual lines/direction (identities quoted, dst.hbone_addr unquoted).
```
Also verify with a valid homelab client certificate that OIDC login/federation works and an authenticated, DB-backed Vikunja API call (e.g. `/api/v1/projects` with a user token) succeeds; `/api/v1/info` alone is not proof of Postgres connectivity (`verify-full` TLS). Confirm Vikunja and authz pods remain Ready, `kubectl get httpproxy -A` shows all Valid True, and other Contour routes remain healthy.

- [ ] **Step 6: Post-merge negative verification (PR 6)**

Run Job-owned ambient/plaintext probes with Calico-admitted labels but the wrong SA or no ambient identity; all probes targeting Vikunja must use the `projectcontour` namespace with Envoy/authz labels so Calico's source selectors admit them and the Istio principal is what is tested:
```bash
# 1. Ambient probe with authz labels but default SA cannot reach Vikunja:3456.
/tmp/istio-probe-job.sh vikunja-deny-authz-default projectcontour 'app=python-envoy-authz,istio.io/dataplane-mode=ambient' default curlimages/curl:8.11.1 'curl -sS --max-time 5 -o /dev/null -w "%{http_code}\n" http://vikunja.default.svc.cluster.local/api/v1/info'
# Expected: Job failed/no JSON (default SA is not an allowed principal; Calico admits 15008 via authz label).

# 2. Ambient probe with Envoy labels but default SA cannot reach Vikunja:3456.
/tmp/istio-probe-job.sh vikunja-deny-envoy-default projectcontour 'app=envoy,istio.io/dataplane-mode=ambient' default curlimages/curl:8.11.1 'curl -sS --max-time 5 -o /dev/null -w "%{http_code}\n" http://vikunja.default.svc.cluster.local/api/v1/info'
# Expected: Job failed/no JSON (wrong SA; Calico admits 15008 via Envoy label).

# 3. Non-ambient/plaintext probe with authz labels cannot reach Vikunja:3456.
/tmp/istio-probe-job.sh vikunja-deny-plaintext-authz projectcontour 'app=python-envoy-authz' default curlimages/curl:8.11.1 'curl -sS --max-time 5 -o /dev/null -w "%{http_code}\n" http://vikunja.default.svc.cluster.local/api/v1/info'
# Expected: Job failed/no JSON (missing identity; ALLOW policy rejects; Calico admits 3456 for authz label).

kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=5m --tail=500 | grep -E 'allow policies exist, but none allowed' || true
# Expected: destination-ztunnel policy-denial lines; inspect/record actual identities/ports.
# Record which layer denied each probe (ztunnel policy logs and any Calico evidence); do not claim
# Calico enforces the inner port for HBONE traffic unless observed evidence confirms it.
kubectl -n projectcontour get ds envoy
kubectl -n projectcontour get pods -l app=python-envoy-authz --no-headers | wc -l
kubectl -n default get pods -l app.kubernetes.io/name=vikunja --no-headers | wc -l
# Expected: Envoy 5 Ready, authz pod count 2, Vikunja pod count 1; probe Jobs deleted.
```
Direct non-Envoy/non-authz ingress remains blocked by Calico. If any negative test unexpectedly succeeds, stop and investigate; do not remove the policy as a mitigation, because under the live mesh-wide default deny removing the sole ALLOW policy while Vikunja is still enrolled denies its captured inbound traffic (fail-closed), not default-allow. Verify probe Jobs are gone (`kubectl get jobs -A | grep vikunja-deny- || true`).

- [ ] **Step 7: Rollback reference**

Revert PR 6 first. Under the live mesh-wide default deny, removing the sole Vikunja ALLOW policy while Vikunja remains enrolled denies all its captured inbound traffic (fail-closed, not a relaxation); unmesh Vikunja (ambient label removal plus rollout) before deleting the policy if default-allow behavior is wanted. Vikunja no longer has a NetworkPolicy (#1835), so no Calico rule restricts its ingress after that; Envoy/authz remain enrolled. Continue strict reverse order PR 5 → PR 4 → PR 3 → PR 2 → PR 1 only after PR 6 is reverted.

---

### Task 7: Audit Vikunja stack and record runbook (PR 7)

**Files:**
- Create: `docs/istio-ambient-runbook.md`

**Interfaces:**
- Consumes: all workloads and policies from Tasks 1–6.
- Produces: audit record and durable runbook for the ambient enrollment; no manifest changes are expected unless the audit finds an unexpected caller.

- [ ] **Step 1: Create branch from latest `origin/main` (after PR 6 merged)**

```bash
git fetch origin
git switch -c docs/istio-vikunja-audit origin/main
```

- [ ] **Step 2: Run the stack audit and capture evidence**

The caller inventory was run before enforcement (Task 1 baseline and Task 4 before authz enrollment); repeat it here with observed traffic and deny logs. Include `vendored/` and rendered manifests, not just root YAML.
```bash
kubectl get authorizationpolicy -A -o json | jq -r '.items[] | [.metadata.namespace, .metadata.name, .spec.action] | @tsv'
kubectl get networkpolicy -A
kubectl get pods -A -l istio.io/dataplane-mode=ambient -o wide
kubectl -n default get pods --show-labels
kubectl -n default get networkpolicy vikunja -o yaml
kubectl -n projectcontour get networkpolicy python-envoy-authz -o yaml
rg -n 'python-envoy-authz|vikunja\.default|VIKUNJA_AUTH_OPENID|VIKUNJA_API_BASE|3456|5000|5001' --glob '*.yaml'
kubectl kustomize vendored/contour | rg -n 'python-envoy-authz|vikunja\.default|VIKUNJA_AUTH_OPENID|VIKUNJA_API_BASE|3456|5000|5001'
# Also check ztunnel logs/metrics for denied or unexpected connections after the probes.
kubectl -n istio-system logs -l app=ztunnel --all-pods=true --max-log-requests=8 --since=10m --tail=500 | grep -Ei 'allow policies exist|denied|error=' || true
```
Record the **actual** observed callers. Expected baseline to compare against is the four matrix rows in the spec:
- Envoy (`projectcontour/envoy`) → Vikunja `3456` (Task 6 policy).
- `python-envoy-authz` (`projectcontour/python-envoy-authz`) → Vikunja `3456` (Task 6 policy).
- Vikunja (`default/vikunja`) → `python-envoy-authz` `5001` (Task 4 policy, active from Task 5).
- Envoy → `python-envoy-authz` `5000` (Task 4 policy, active from Task 5).
- Kubelet probes are link-local and exempt; Vikunja → CNPG `default-rw:5432` (`verify-full` TLS) is out-of-mesh and needs no policy now; the bootstrap Job is not enrolled and talks only to Postgres.
If any additional caller appears, stop and report it rather than adding a broad rule; update the design first.

- [ ] **Step 3: Create `docs/istio-ambient-runbook.md`**

Include these sections and exact facts:
1. **Enrolled workloads and identities** — Envoy DaemonSet (`projectcontour/envoy`), `python-envoy-authz` (`projectcontour/python-envoy-authz`), Vikunja (`default/vikunja`); pod-level `istio.io/dataplane-mode: ambient`; no namespaces enrolled; no waypoint/Gateway API.
2. **Policies and rollout order** — table of `AuthorizationPolicy/vikunja-allow` (`default`, selector labels, Envoy/authz principals → `3456`) and `AuthorizationPolicy/python-envoy-authz-allow` (`projectcontour`, selector `app: python-envoy-authz`, Envoy → `5000`, Vikunja → `5001`), plus the NetworkPolicy source-specific `15008` ports on the existing Envoy/Vikunja rules and the `169.254.7.127/32` probe allowance. Record the safe enrollment order: PR 2 Envoy, PR 3 Vikunja, PR 4 pre-stage authz policy, PR 5 enroll authz, PR 6 add Vikunja policy, PR 7 audit/runbook.
3. **Traffic matrix and audit result** — record the actual observed matrix (including `python-envoy-authz` → projectcontour OTel collector `4317`), plus whether any additional Vikunja-stack AuthorizationPolicy is needed; Postgres/CNPG remains out-of-mesh (future enrollment would need an allow rule from `default/vikunja` on `5432`, plus CNPG self-replication/metrics rules).
4. **Validation commands** — the positive and negative checks from Tasks 5 and 6 (Job-owned probes, never-true readinessGates, automount off, ztunnel workload identity/access-log and deny-log evidence, not just HTTP statuses), and how to check `istio.io/dataplane-mode=ambient` pods and AuthorizationPolicies.
5. **Rollback order** — strict reverse order PR 6 → PR 5 → PR 4 → PR 3 → PR 2 → PR 1. Under the live mesh-wide default deny, reverting a sole ALLOW policy while the workload is still enrolled denies its captured inbound traffic (fail-closed), not default-allow; unmesh the workload first, and removing `allow-nothing` itself is what restores default-allow (security relaxation). For enrollment rollbacks (PR 5 authz, PR 3 Vikunja, PR 2 Envoy), remove ambient labels/annotations and SA references first and wait for workload rollouts before removing `15008`/link-local NetworkPolicy rules (historical: #1835 later removed both NetworkPolicies entirely, so meshed Vikunja/authz have no NetworkPolicy to remove); delete dedicated SAs after rollout. Full uninstall: unenroll all pods, remove apps (disable root auto-sync first for emergency manual teardown), delete orphaned `ValidatingWebhookConfiguration/istiod-default-validator` before istiod/namespace/CRDs, recover any stale per-node CNI entry before removing `/opt/cni/bin/istio-cni`, then manually delete the orphaned Istio CRDs; base app has no prune/no finalizer. Verify fresh pods on every node after rollback.
6. **Operational notes** — do not add a restrictive `AuthorizationPolicy` to Envoy ingress (keep the one-empty-rule `envoy-allow-all` required under the mesh-wide default deny, since Envoy's inbound bypass still accepts HBONE from meshed callers) and do not set namespace-wide STRICT; keep required `15008` ports attached to existing source selectors and allow `169.254.7.127/32` for probes before enrolling any new pod; for negative probes record whether denial came from ztunnel policy logs (and any Calico evidence) rather than assuming which layer saw HBONE — for meshed HBONE traffic Calico sees only outer `15008` and cannot enforce the inner port or identity — and treat Calico as defense-in-depth for non-meshed/plaintext traffic unless evidence confirms its role; Calico `workloadSourceSpoofing` is left at its default (`Disabled`) because no chart adds the annotation, and if RPF drops are ever observed add the `FelixConfiguration/default` gate and narrow PodCIDR annotation together plus an admission restriction; Envoy carries the Alpha `ambient.istio.io/bypass-inbound-capture: "true"` annotation (external inbound bypasses ztunnel; outbound still depends on ztunnel and DaemonSet availability alerting is a follow-up); ztunnel limits remain low for now; Gateway API/waypoint deferred.

**Post-rollout note (2026-12-21):** PRs #1832–#1835 expanded these
runbook deliverables beyond what Task 7 originally shipped — the live
mesh-wide default deny (`istio-system/allow-nothing`) with the
`envoy-allow-all` boundary rule, removal of the Vikunja/authz
NetworkPolicies (AuthorizationPolicy as the sole ingress layer for meshed
workloads), pod-level enrollment as current state with the namespace target
deferred until every pod in the namespace has its own ALLOW policy, Calico
outer-`15008`/denial-layer/`workloadSourceSpoofing` guidance, and node
untaint/fail-closed notes. The live runbook is authoritative; this task's
original deliverable list is kept as the historical record.

- [ ] **Step 4: Stage, diff-check, commit, and open PR 7**

```bash
git add docs/istio-ambient-runbook.md
git diff --cached --check
git commit -m "docs(istio): add ambient mesh runbook and stack audit"
git push -u origin docs/istio-vikunja-audit
gh pr create --base main --head docs/istio-vikunja-audit \
  --title "docs(istio): add ambient mesh runbook and stack audit" \
  --body "Records the Vikunja-stack AuthorizationPolicy audit: only the Envoy/authz <-> Vikunja and Envoy/Vikunja <-> authz paths need policies today; Postgres stays out of mesh. Adds the operational runbook and strict rollback order. Spec: docs/superpowers/specs/2026-12-20-istio-ambient-design.md"
```
Expected: no manifest changes in this PR unless the observed audit finds an unexpected caller; audit evidence records the actual matrix and any follow-up.

- [ ] **Step 5: Post-merge verification**

Confirm `kubectl get authorizationpolicy -A` still shows only the two intended policies and no workload other than Envoy, authz, and Vikunja has the ambient label. Report completion and any follow-up (Postgres enrollment) separately.
