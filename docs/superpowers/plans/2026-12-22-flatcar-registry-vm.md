# Flatcar Registry VM and DynDNS Webhook Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Move `webhook-dyn-dnsimple` into Kubernetes first, then replace the AlmaLinux `vmcent74docker` host with a minimal Flatcar Container Linux VM named `vmflatregistry01` that runs only `registry:2` and containerized node-exporter on the same IP, hostname, certificate, and 38 GiB registry data, and finally retire the old VM and its dead services.

**Architecture:** Two ordered deliverables. First, a one-replica `webhook-dyn-dnsimple` Deployment in `default` backed by External Secrets/Bitwarden and served through the existing `webhooks.somemissing.info` Certificate/HTTPProxy using two Contour prefix rewrites. Then a fresh Flatcar stable VM on the NAS (q35, 2 vCPU, 4 GiB, 20 GiB thin OS LV) configured by secret-free Butane/Ignition via QEMU fw_cfg, with `docker-data01` mounted by UUID at `/var/lib/registrydisk`, a systemd-managed registry container, and a host-network node-exporter container. Cleanup happens only after a soak.

**Tech Stack:** Kubernetes manifests (ArgoCD root directory, ServerSideApply), Contour HTTPProxy pathRewritePolicy, External Secrets → Bitwarden Secrets Manager, Flatcar Container Linux (Ignition/Butane, Docker, systemd, update-engine/locksmithd), libvirt/QEMU on NAS, LVM thin provisioning, wyng, Ansible, OPNsense dnsmasq, GPG image verification.

**Spec:** `docs/superpowers/specs/2026-12-22-flatcar-registry-vm-design.md`

**Status:** provisioning and cutover are complete; the two-week soak ends about 2027-01-06 UTC and final old-VM cleanup is pending (see `infra/flatcar/README.md`).

## Global Constraints

- Client-visible registry facts stay identical: hostname `vmcent74docker.homelab.somemissing.info`, IP/MAC `172.16.1.128` / `00:15:5d:00:e2:0a`, same `registry.crt`/`registry.key` (CN `registry.apps.nickv.me`, cert SHA-256 fingerprint `FF:A1:ED:78:6B:7A:6F:E7:BA:ED:89:D2:A3:AC:24:05:EB:28:73:52:1B:71:90:90:CE:12:94:A2:DC:3D:E1:92`, valid to 2030), no auth, `REGISTRY_STORAGE_DELETE_ENABLED=true`, TLS on port 443.
- Registry image: `registry:2@sha256:a3d8aaa63ed8681a604f1dea0aa03f100d5895b6a58ace528858a7b332415373`.
- Registry data disk `volume-high/docker-data01` ext4 partition UUID `adaa5ca2-6507-4de2-a232-35847a1d0efd`; mount at `/var/lib/registrydisk` via `var-lib-registrydisk.mount` using `/dev/disk/by-uuid/...`; never put the data disk in `storage.filesystems`; never mount it at `/var/lib/docker`; bind only `/var/lib/registrydisk/volumes/registry/_data:/var/lib/registry`.
- New VM: libvirt domain/LV/wyng name `vmflatregistry01`, q35, 2 vCPU, 4096 MiB, 20 GiB thin raw OS LV (`volume01/vms`), Flatcar stable qemu image verified by GPG key `E25D9AED0593B34A`, Ignition via fw_cfg `opt/org.flatcar-linux/config`, `acpi=on`; only listeners 22, 443, 9100; no root SSH; `core` key `~/.ssh/vmware.pub`; no port 80/8080/webhook services on the VM.
- Node exporter: `quay.io/prometheus/node-exporter:v1.13.1@sha256:011e2d12c5bff759b90804bda642664775d7b4b127bf5148539bb82d3f590bb7`, host network, `--path.procfs=/host/proc --path.sysfs=/host/sys --path.rootfs=/host`, ro binds `/proc:/host/proc`, `/sys:/host/sys`, `/:/host:ro,rslave`, journald logs; preserves `prometheus-ext.yaml` target `vmcent74docker.homelab.somemissing.info:9100` unchanged.
- Flatcar auto-update/reboot: `/etc/flatcar/update.conf` has `REBOOT_STRATEGY=reboot`, `LOCKSMITHD_REBOOT_WINDOW_START="Sun 03:00"`, `LOCKSMITHD_REBOOT_WINDOW_LENGTH=1h`.
- Webhook: namespace `default`, Bitwarden Secrets Manager project `b6655361-e5c6-41ac-ac2f-b1a8000b953d`, items `webhook-dyn-dnsimple-authentication` and `webhook-dyn-dnsimple-api-key`, ExternalSecret/Secret `webhook-dyn-dnsimple-env` keys `AUTHENTICATION` and `DNSIMPLE_API_KEY` (the API key is distinct from cert-manager's `dnsimple-api-token`), image `registry.apps.nickv.me/webhook-dyn-dnsimple@sha256:eb6c41666831897c9a7104539076ec192a595126e172fc3e20ac23aac8e0a6d0`, plain env `DNSIMPLE_ACCOUNT_ID=70692`, `DNS_TTL=180`, `PYTHONDONTWRITEBYTECODE=1`, port 8080 named `http`, Service port 80, read-only rootfs with writable `/tmp` emptyDir and `fsGroup: 65534`, no PVC/VolSync.
- Keep `proxy_webhooks.yaml` `Certificate/webhooks-somemissing-info-cert`, `Secret/webhooks-somemissing-info-tls`, and virtualhost TLS `webhooks.somemissing.info` unchanged. Routes only `/nic/update` and `/16357109-5490-4a34-8d1e-f0f142b5c0f5/webhook-dyn-dnsimple` with `replacePrefix` to `/`; no catch-all `/` route; remove only the ExternalName `Service/webhooks` during route cutover. Keep both OPNsense custom `dyndns2` accounts and the `freedns` account; leave DNS IaC (`~/Documents/workspace/code/configuration/dnsimple`) untouched.
- Never commit/echo/log the TLS private key or webhook secrets; TLS staging is root/user-private `0700` dir with `0600` files; keys are copied to the new VM via stdin, never in Ignition/git/argv output. Never boot old and new VMs together with the same MAC, never attach `docker-data01` to both, never destroy old OS disk/data before the soak and a verified wyng session.
- `webhook-sleep-as-android` and `webhook-txt-dnsimple` are retired with the old VM. Shutting down the old VM stops web02's certbot DNS-01 hook; confirm owner acceptance or finish web02 decommission first (`web.apps.somemissing.info` cert expires 2027-02-04).
- Keep `prometheus-ext.yaml` and Thanos PodCIDR policy unchanged; keep Ansible `files/piiot/registry.apps.nickv.me.crt`; preserve unrelated dirty working-tree changes in `infra/docker` and elsewhere. Stage explicit paths only. User merges PRs and confirms the soak boundary; `~/Documents/workspace/infra` is not a git repo.

## Review Focus

1. **Untracked YAML silently skipped by CI validators:** `.ci/validate.sh` uses `git ls-files`; new `webhook-dyn-dnsimple.yaml` must be registered with `git add -N` and asserted by validators in Task 1.
2. **Non-root + read-only rootfs `/tmp` crash:** UID/GID 65534 cannot write a root-owned emptyDir; `fsGroup: 65534` plus `/tmp` emptyDir must be asserted and the pod must become Ready and answer port-forward in Task 1. A missing `fsGroup`/emptyDir causes a CrashLoop or failed Gunicorn temp writes.
3. **Systemd mount unit name/path mismatch or data-disk wipe:** `/var/lib/registrydisk` has no hyphen, matching `var-lib-registrydisk.mount` (a hyphen would require `\x2d` escaping); the data disk must not appear in `storage.filesystems`. Pinned by Butane/Ignition assertions in Task 3 and `findmnt`/catalog checks in Task 5.
4. **Contour path rewrite and direct `/` behavior:** wrong rewrite routes would make OPNsense DynDNS fail or expose a catch-all; direct `/` must stay 404 and both rewritten paths must reach the Flask `/` handler (401 without auth). Pinned by yq route assertions, HTTPS status checks, and the OPNsense update verification in Task 2.
5. **Wrong webhook secrets or DNSimple token mismatch:** cert-manager's `dnsimple-api-token` is different from the running webhook's `DNSIMPLE_API_KEY`; `AUTHENTICATION` must retain all three hostnames. Pinned by non-printing env validation/Bitwarden creation, ExternalSecret key assertions in Task 1, and successful updates for both `clmb.dyn.nickv.me` and `somemissing.info` in Task 2.
6. **TLS private key leakage or premature registry start:** key material must not appear in Ignition/git/logs/staging permissions; registry must wait for cert/key before starting. Pinned by source scans, `stat`/match checks, and the `ConditionPathExists` assertions in Tasks 1–5.
7. **Wrong registry data path or old Docker resurrection:** binding `/var/lib/registrydisk/volumes/registry/_data` (not `/var/lib/docker`) preserves the 88 repos and tag catalog and avoids mounting old Docker root; stale old-host Docker dirs must be removed only after soak while retaining `volumes/registry/_data` and `lost+found`. Pinned by unit assertions, baseline/current catalog+tag comparisons, scratch push/pull, and Task 7 prune checks.
8. **web02 certbot consequence when old VM stops:** removing `webhook-txt-dnsimple` stops renewal of `web.apps.somemissing.info`. Pinned by an explicit owner-acceptance/check precondition before old-VM shutdown/removal in Tasks 5 and 7.

---

## File Structure

| File | Responsibility |
|---|---|
| `webhook-dyn-dnsimple.yaml` (create) | Namespace `default`: ExternalSecret `webhook-dyn-dnsimple-env`, Deployment `webhook-dyn-dnsimple`, Service `webhook-dyn-dnsimple` |
| `proxy_webhooks.yaml` (modify, cutover) | Keep Certificate/HTTPProxy TLS; replace catch-all route with two rewritten DynDNS routes; remove ExternalName `Service/webhooks` |
| Ansible repo (`~/Documents/workspace/misc/ansible`) | Remove docker host from inventory/plays/docs; delete `vmcent74docker.yml`; preserve web02 entries |
| Router dnsmasq files (`~/Documents/workspace/infra/router/`) | Remove stale `telegraf/stats/jellyfin` CNAMEs; keep `registry.apps.nickv.me` and live CNAMEs; OPNsense DynDNS accounts untouched |
| `~/Documents/workspace/infra/flatcar/` (create, not git) | `registry.bu.yaml` (secret-free Butane), `registry.ign` (generated, secret-free), `provision-vmflatregistry01.sh`, `README.md` runbook/record |
| NAS `/var/lib/libvirt/flatcar/` | Verified Flatcar qemu image/signature/version, root-owned Ignition at `vmflatregistry01/ignition.json` |
| `~/Documents/workspace/infra/AGENTS.md`, `backup-topology.md` | Document Flatcar registry host, `flatcar/` directory, wyng coverage, updated cleanup state |
| `~/Documents/workspace/infra/docker/` old scripts | Delete only retired registry/Traefik/Prometheus/fluentd/webhook/cadvisor/ping-exporter scripts after soak; leave dirty unrelated files |
| NAS/DSK runtime state | Old `vmcentdocker01` stopped without data disk during soak; after soak undefine + remove old OS LV/snapshots + prune old data-disk directories |
| `~/.ssh/config`, `~/.ssh/known_hosts` (workstation) | Keep `Host docker` hostname/key, change `User root` → `User core`; refresh host key after cutover |

---

### Task 1: Add `webhook-dyn-dnsimple.yaml` and Bitwarden-backed secrets

**Files:**
- Create: `webhook-dyn-dnsimple.yaml`
- Bitwarden Secrets Manager project `b6655361-e5c6-41ac-ac2f-b1a8000b953d`: create `webhook-dyn-dnsimple-authentication`, `webhook-dyn-dnsimple-api-key`
- Reference: `selfoss.yaml` ExternalSecret/Deployment patterns, `proxy_webhooks.yaml`, `.ci/validate.sh`

**Interfaces:**
- Consumes: `ClusterSecretStore/default` (Bitwarden Secrets Manager), existing old VM container `webhook-dyn-dnsimple` env, local registry digest `registry.apps.nickv.me/webhook-dyn-dnsimple@sha256:eb6c41666831897c9a7104539076ec192a595126e172fc3e20ac23aac8e0a6d0`.
- Produces: `ExternalSecret/webhook-dyn-dnsimple-env` → `Secret/webhook-dyn-dnsimple-env` (`AUTHENTICATION`, `DNSIMPLE_API_KEY`), `Deployment/webhook-dyn-dnsimple` (1 replica, port 8080 named `http`), `Service/webhook-dyn-dnsimple` (port 80 → `http`), all in `default`. Tasks 2 and 5 route/verify against this Service.

- [ ] **Step 1: Create the feature branch**

After the design/plan PR is merged into `main`:

```bash
cd ~/Documents/workspace/infra/k8s-manifests/vmubtkube-a
git checkout main && git pull
git checkout -b feat/webhook-dyn-dnsimple
test -f docs/superpowers/specs/2026-12-22-flatcar-registry-vm-design.md && test -f docs/superpowers/plans/2026-12-22-flatcar-registry-vm.md
```

Expected: branch is `feat/webhook-dyn-dnsimple`; exit 0.

- [ ] **Step 2: Capture old container env without printing secret values**

Ensure the old VM is still running and the old container is running. Capture its env into a user-private file, then validate only key names/non-secret values and hostname keys:

```bash
install -d -m 0700 "$HOME/.cache/webhook-dyn-dnsimple"
install -m 0600 /dev/null "$HOME/.cache/webhook-dyn-dnsimple/env"
ssh docker "docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' webhook-dyn-dnsimple" \
  > "$HOME/.cache/webhook-dyn-dnsimple/env"

grep -E '^(AUTHENTICATION|DNS_TTL|DNSIMPLE_ACCOUNT_ID|DNSIMPLE_API_KEY)=' \
  "$HOME/.cache/webhook-dyn-dnsimple/env" | cut -d= -f1 | sort
grep -qx 'DNS_TTL=180' "$HOME/.cache/webhook-dyn-dnsimple/env"
grep -qx 'DNSIMPLE_ACCOUNT_ID=70692' "$HOME/.cache/webhook-dyn-dnsimple/env"
AUTH=$(sed -n 's/^AUTHENTICATION=//p' "$HOME/.cache/webhook-dyn-dnsimple/env")
KEY=$(sed -n 's/^DNSIMPLE_API_KEY=//p' "$HOME/.cache/webhook-dyn-dnsimple/env")
printf '%s' "$AUTH" | jq -e 'keys | sort == ["clmb.dyn.nickv.me","parents.dyn.nickv.me","somemissing.info"]'
test -n "$KEY"
CERT=~/Documents/workspace/infra/k8s/registry/registry.crt
regctl registry set registry.apps.nickv.me --cacert "$(cat "$CERT")" >/dev/null
regctl manifest head registry.apps.nickv.me/webhook-dyn-dnsimple@sha256:eb6c41666831897c9a7104539076ec192a595126e172fc3e20ac23aac8e0a6d0
```

Expected: exactly four key names printed; both grep tests exit 0; jq prints `true`; `KEY` non-empty; registry manifest head returns the same digest. Never print `$AUTH` or `$KEY`.

- [ ] **Step 3: Create the two Bitwarden secrets**

Use the Bitwarden Secrets Manager web UI or an authenticated `bws` session to create the items in project `b6655361-e5c6-41ac-ac2f-b1a8000b953d` (write the exact values from the root-only env file; do not paste them into the transcript or a command line with trace/history enabled). If `bws` has no local profile, prefix the calls with the cluster machine token in a shell variable (never print it): `BWS_ACCESS_TOKEN="$(kubectl -n external-secrets get secret bitwarden-access-token -o jsonpath='{.data.token}' | base64 -d)"`. If using `bws`, this non-echoing form is acceptable:

```bash
set +o history
bws secret create webhook-dyn-dnsimple-authentication "$AUTH" b6655361-e5c6-41ac-ac2f-b1a8000b953d -o none
bws secret create webhook-dyn-dnsimple-api-key "$KEY" b6655361-e5c6-41ac-ac2f-b1a8000b953d -o none
unset AUTH KEY
bws secret list -o json | jq -r '.[].key' | sort
```

Expected: the list contains `webhook-dyn-dnsimple-api-key` and `webhook-dyn-dnsimple-authentication` (no secret values printed).

- [ ] **Step 4: Author `webhook-dyn-dnsimple.yaml`**

Create the file in `default` with these three resources in order; use label/selector pairs on both Deployment and Service: `app.kubernetes.io/name: webhook-dyn-dnsimple`, `app.kubernetes.io/component: webhook-dyn-dnsimple`.

1. **ExternalSecret** (`external-secrets.io/v1`, name `webhook-dyn-dnsimple-env`):
   - `refreshInterval: 300s`; `secretStoreRef: {name: default, kind: ClusterSecretStore}`; `target.name: webhook-dyn-dnsimple-env`.
   - Two `data` entries with `conversionStrategy: Default`, `decodingStrategy: None`, `metadataPolicy: None`:
     - `secretKey: AUTHENTICATION`, `remoteRef.key: webhook-dyn-dnsimple-authentication`
     - `secretKey: DNSIMPLE_API_KEY`, `remoteRef.key: webhook-dyn-dnsimple-api-key`
2. **Service** (`v1`, name `webhook-dyn-dnsimple`): `type: ClusterIP`; port `name: http`, `port: 80`, `targetPort: http`, TCP; selector both labels.
3. **Deployment** (`apps/v1`, name `webhook-dyn-dnsimple`): labels/selector both labels; annotation `reloader.stakater.com/auto: "true"`; `replicas: 1`; template labels both labels.
   - Pod spec: `automountServiceAccountToken: false`; securityContext `seccompProfile.type: RuntimeDefault`, `runAsNonRoot: true`, `runAsUser: 65534`, `runAsGroup: 65534`, `fsGroup: 65534`, `fsGroupChangePolicy: OnRootMismatch`.
   - Container `webhook-dyn-dnsimple`: `image: registry.apps.nickv.me/webhook-dyn-dnsimple@sha256:eb6c41666831897c9a7104539076ec192a595126e172fc3e20ac23aac8e0a6d0`; `imagePullPolicy: IfNotPresent`; securityContext `allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true`, `capabilities.drop: [ALL]`.
   - Port `name: http`, `containerPort: 8080`, TCP.
   - `envFrom: [{secretRef: {name: webhook-dyn-dnsimple-env}}]`; `env`: `DNSIMPLE_ACCOUNT_ID=70692`, `DNS_TTL=180`, `PYTHONDONTWRITEBYTECODE=1`.
   - `readinessProbe` and `livenessProbe`: `tcpSocket.port: http`; readiness `initialDelaySeconds: 2`, `periodSeconds: 5`, `failureThreshold: 3`; liveness `initialDelaySeconds: 5`, `periodSeconds: 20`, `failureThreshold: 3`.
   - Resources: requests `cpu: 10m`, `memory: 32Mi`; limits `cpu: 200m`, `memory: 128Mi`.
   - `volumeMounts: [{name: tmp, mountPath: /tmp}]`; `volumes: [{name: tmp, emptyDir: {}}]`.
   - No PVC, VolSync, ServiceMonitor, or PodDisruptionBudget.

- [ ] **Step 5: Assert the manifest contract and run CI validators**

```bash
yq -o=json webhook-dyn-dnsimple.yaml | jq -e 'select(.kind == "ExternalSecret") | (.spec.secretStoreRef.name == "default") and ([.spec.data[].secretKey] | sort == ["AUTHENTICATION","DNSIMPLE_API_KEY"]) and ([.spec.data[].remoteRef.key] | sort == ["webhook-dyn-dnsimple-api-key","webhook-dyn-dnsimple-authentication"])' >/dev/null
yq -o=json webhook-dyn-dnsimple.yaml | jq -e 'select(.kind == "Service") | (.spec.type == "ClusterIP") and (.spec.ports[0].port == 80) and (.spec.ports[0].targetPort == "http") and (.spec.selector["app.kubernetes.io/name"] == "webhook-dyn-dnsimple")' >/dev/null
yq -o=json webhook-dyn-dnsimple.yaml | jq -e 'select(.kind == "Deployment") | (.spec.replicas == 1) and (.spec.template.spec.automountServiceAccountToken == false) and (.spec.template.spec.securityContext.runAsUser == 65534) and (.spec.template.spec.securityContext.fsGroup == 65534) and (.spec.template.spec.containers[0].image == "registry.apps.nickv.me/webhook-dyn-dnsimple@sha256:eb6c41666831897c9a7104539076ec192a595126e172fc3e20ac23aac8e0a6d0") and (.spec.template.spec.containers[0].securityContext.readOnlyRootFilesystem == true) and (.spec.template.spec.containers[0].securityContext.allowPrivilegeEscalation == false) and ((.spec.template.spec.containers[0].ports[0].containerPort) == 8080)' >/dev/null
yq -o=json webhook-dyn-dnsimple.yaml | jq -e 'select(.kind == "Deployment") | ((.spec.template.spec.containers[0].volumeMounts | map(.mountPath) | index("/tmp")) != null) and ((.spec.template.spec.volumes | map(select(.name == "tmp" and has("emptyDir"))) | length) == 1)' >/dev/null
yq -o=json webhook-dyn-dnsimple.yaml | jq -e 'select(.kind == "Deployment") | (.spec.template.spec.containers[0].envFrom[0].secretRef.name == "webhook-dyn-dnsimple-env") and ([.spec.template.spec.containers[0].env[].name] | sort == ["DNSIMPLE_ACCOUNT_ID","DNS_TTL","PYTHONDONTWRITEBYTECODE"]) and (.spec.template.spec.containers[0].env[] | select(.name == "DNSIMPLE_ACCOUNT_ID").value == "70692") and (.spec.template.spec.containers[0].env[] | select(.name == "DNS_TTL").value == "180")' >/dev/null
git add -N webhook-dyn-dnsimple.yaml
git ls-files webhook-dyn-dnsimple.yaml | grep -qx webhook-dyn-dnsimple.yaml
sh .ci/validate.sh
sh .ci/validate-pluto.sh
sh .ci/validate-helm.sh
sh .ci/verify-images.sh
```

Expected: all jq/grep tests exit 0; `git ls-files` prints `webhook-dyn-dnsimple.yaml`; all four validation scripts exit 0. Do not add this digest-only image to `renovate.json` or change `.ci/mirror-images.sh`.

- [ ] **Step 6: Commit and open PR 1; after merge verify the deployment**

```bash
git add webhook-dyn-dnsimple.yaml
git commit -m "feat(webhook): deploy dyn dnsimple webhook in cluster"
```

Open PR 1 from `feat/webhook-dyn-dnsimple`; wait for the user to merge it and ArgoCD to sync. Then, on `main`:

```bash
kubectl -n default get externalsecret webhook-dyn-dnsimple-env -o jsonpath='{range .status.conditions[*]}{.type}={.status} {end}{"\n"}'
kubectl -n default get secret webhook-dyn-dnsimple-env -o json | jq -r '.data | keys[]' | sort
kubectl -n default rollout status deploy/webhook-dyn-dnsimple --timeout=2m
kubectl -n default get pod -l app.kubernetes.io/name=webhook-dyn-dnsimple -o jsonpath='{.items[0].status.containerStatuses[0].ready}{"\n"}'
```

Expected: `Ready=True SecretSynced`; Secret keys exactly `AUTHENTICATION` and `DNSIMPLE_API_KEY`; rollout succeeds; pod readiness `true`.

```bash
kubectl -n default port-forward svc/webhook-dyn-dnsimple 18080:80 >/tmp/webhook-pf.log 2>&1 &
PF=$!
sleep 2
curl -s -o /dev/null -w '/ -> %{http_code}\n' http://127.0.0.1:18080/
curl -s -o /dev/null -w '/nic/update -> %{http_code}\n' http://127.0.0.1:18080/nic/update
kill "$PF"
```

Expected: `/ -> 401` and `/nic/update -> 401` (connection alive; Flask rejects missing Basic auth); not 000/404/500. If not ready, inspect `kubectl -n default logs deploy/webhook-dyn-dnsimple` and ExternalSecret status before continuing; never print Secret values.

---

### Task 2: Cut over `proxy_webhooks.yaml` to the in-cluster webhook

**Files:**
- Modify: `proxy_webhooks.yaml`
- Verify: existing OPNsense DynDNS accounts, `webhooks.somemissing.info` cert, DNS IaC untouched

**Interfaces:**
- Consumes: `Service/webhook-dyn-dnsimple` port 80 (Task 1); existing `Certificate/webhooks-somemissing-info-cert` → `Secret/webhooks-somemissing-info-tls`; old VM container `webhook-dyn-dnsimple` still running as rollback.
- Produces: `HTTPProxy/webhooks-somemissing-info` with exactly two rewritten routes and no ExternalName `Service/webhooks`; old VM webhook becomes idle until Task 5.

- [ ] **Step 1: Create branch, record pre-cutover cert and confirm rollback state**

```bash
git checkout main && git pull
git checkout -b feat/webhook-cutover
kubectl -n default rollout status deploy/webhook-dyn-dnsimple --timeout=2m
ssh docker "docker ps --format '{{.Names}}'" | grep -qx webhook-dyn-dnsimple && echo OLD_WEBHOOK_RUNNING
echo | openssl s_client -connect webhooks.somemissing.info:443 -servername webhooks.somemissing.info 2>/dev/null \
  | openssl x509 -noout -fingerprint -sha256 > /tmp/webhooks-cert-before.txt
cat /tmp/webhooks-cert-before.txt
git status --short
```

Expected: new Deployment ready; `OLD_WEBHOOK_RUNNING`; pre-cutover cert fingerprint recorded; clean working tree.

- [ ] **Step 2: Edit `proxy_webhooks.yaml`**

Keep the existing `Certificate/webhooks-somemissing-info-cert` document byte-for-byte (commonName/dnsNames `webhooks.somemissing.info`, secret `webhooks-somemissing-info-tls`) and keep `HTTPProxy` virtualhost `fqdn: webhooks.somemissing.info` and `tls.secretName: webhooks-somemissing-info-tls` unchanged. Replace `routes` with exactly these two entries and delete the trailing ExternalName `Service/webhooks` document:

```yaml
  routes:
    - conditions:
        - prefix: /nic/update
      pathRewritePolicy:
        replacePrefix:
          - prefix: /nic/update
            replacement: /
      services:
        - name: webhook-dyn-dnsimple
          port: 80
    - conditions:
        - prefix: /16357109-5490-4a34-8d1e-f0f142b5c0f5/webhook-dyn-dnsimple
      pathRewritePolicy:
        replacePrefix:
          - prefix: /16357109-5490-4a34-8d1e-f0f142b5c0f5/webhook-dyn-dnsimple
            replacement: /
      services:
        - name: webhook-dyn-dnsimple
          port: 80
```

Do not add a `/` catch-all route and do not change the Certificate/TLS block.

- [ ] **Step 3: Assert routing contract, validate, and commit PR 2**

```bash
yq -o=json proxy_webhooks.yaml | jq -e 'select(.kind == "Certificate") | (.spec.secretName == "webhooks-somemissing-info-tls") and (.spec.commonName == "webhooks.somemissing.info")' >/dev/null
yq -o=json proxy_webhooks.yaml | jq -e 'select(.kind == "HTTPProxy") | (.spec.virtualhost.fqdn == "webhooks.somemissing.info") and (.spec.virtualhost.tls.secretName == "webhooks-somemissing-info-tls") and (.spec.routes | length == 2) and ([.spec.routes[].pathRewritePolicy.replacePrefix[0].replacement] | all(. == "/")) and ([.spec.routes[].services[0].name] | all(. == "webhook-dyn-dnsimple"))' >/dev/null
test -z "$(yq 'select(.kind == "Service") | .metadata.name' proxy_webhooks.yaml)" && echo SERVICE_REMOVED
sh .ci/validate.sh
sh .ci/validate-pluto.sh
git add proxy_webhooks.yaml
git commit -m "feat(webhook): route dyn dnsimple paths to cluster service"
```

Open PR 2; wait for the user to merge and ArgoCD to sync. Expected: assertions pass, `SERVICE_REMOVED`, validators exit 0.

- [ ] **Step 4: Verify public routing, TLS, and OPNsense DynDNS after sync**

```bash
kubectl -n default wait --for=condition=Valid httpproxy/webhooks-somemissing-info --timeout=2m
kubectl -n default get svc webhook-dyn-dnsimple -o jsonpath='{.spec.ports[0].port}{"\n"}'
for p in /nic/update /16357109-5490-4a34-8d1e-f0f142b5c0f5/webhook-dyn-dnsimple / /unmatched; do
  curl -sS -o /dev/null -w "$p -> %{http_code}\n" "https://webhooks.somemissing.info$p"
done
echo | openssl s_client -connect webhooks.somemissing.info:443 -servername webhooks.somemissing.info 2>/dev/null \
  | openssl x509 -noout -fingerprint -sha256 > /tmp/webhooks-cert-after.txt
diff -u /tmp/webhooks-cert-before.txt /tmp/webhooks-cert-after.txt
```

Expected: Service port `80`; `/nic/update -> 401`; legacy UUID path -> `401`; `/ -> 404`; `/unmatched -> 404`; cert fingerprint diff empty. Also verify no OPNsense/DNS change: `dig +short @172.16.3.254 webhooks.somemissing.info` still resolves and `dig +short clmb.dyn.nickv.me` returns the current WAN IP (23.112.30.168 unless WAN changed).

Trigger a force update in OPNsense for both custom `dyndns2` accounts (`clmb.dyn.nickv.me`, `somemissing.info`) without editing credentials. Verify OPNsense reports success for both, both records still resolve, and the in-cluster pod logs show requests for both hostnames (do not print Authorization headers or secret values):

```bash
kubectl -n default logs deploy/webhook-dyn-dnsimple --since=10m | grep -c 'request from "clmb.dyn.nickv.me"'
kubectl -n default logs deploy/webhook-dyn-dnsimple --since=10m | grep -c 'request from "somemissing.info"'
dig +short clmb.dyn.nickv.me
dig +short somemissing.info
```

Expected: both grep counts >= 1; DNS answers remain valid; OPNsense custom accounts and `freedns` account remain configured. If they fail, use rollback below; do not proceed to VM work.

- [ ] **Step 5: Rollback note and cleanup of local env staging**

Rollback before registry cutover: revert the PR 2 commit on `main` via a revert PR (restores the ExternalName `Service/webhooks` and catch-all route); the old VM still runs `webhook-dyn-dnsimple` because it is untouched. After both DynDNS accounts succeed, remove the local env staging file (`rm -rf "$HOME/.cache/webhook-dyn-dnsimple"`); do not stop or modify the old VM's webhook container until the registry cutover is verified.

---

### Task 3: Build Flatcar provisioning artifacts and verify the image

**Files:**
- Create: `~/Documents/workspace/infra/flatcar/registry.bu.yaml` (secret-free)
- Create: `~/Documents/workspace/infra/flatcar/registry.ign` (generated, secret-free)
- Create: `~/Documents/workspace/infra/flatcar/provision-vmflatregistry01.sh`
- Create: `~/Documents/workspace/infra/flatcar/README.md`
- NAS: `/var/lib/libvirt/flatcar/images/`, `/var/lib/libvirt/flatcar/vmflatregistry01/ignition.json`

**Interfaces:**
- Consumes: `~/.ssh/vmware.pub` (core SSH public key), node-exporter image ref above, data disk UUID `adaa5ca2-6507-4de2-a232-35847a1d0efd`, registry image digest, Flatcar stable release stream.
- Produces: verified Flatcar raw/qcow2 image plus checksum/version record, secret-free Ignition accepted by Butane, and `provision-vmflatregistry01.sh` that creates OS LV `volume01/vmflatregistry01` + domain `vmflatregistry01` (OS disk + `host-lan` NIC, no data disk, shut off). Task 4 runs it; Tasks 4–5 consume paths in `README.md`.

- [ ] **Step 1: Download and GPG-verify the Flatcar stable image on NAS**

```bash
ssh nas 'sudo sh -s' <<'EOF'
set -eu
install -d -m 0755 /var/lib/libvirt/flatcar/images /var/lib/libvirt/flatcar/vmflatregistry01
cd /var/lib/libvirt/flatcar/images
curl -fsSL -o version.txt https://stable.release.flatcar-linux.net/amd64-usr/current/version.txt
VER=$(sed -n 's/^FLATCAR_VERSION=//p' version.txt)
test -n "$VER"
curl -fsSL -o flatcar_production_qemu_image.img "https://stable.release.flatcar-linux.net/amd64-usr/${VER}/flatcar_production_qemu_image.img"
curl -fsSL -o flatcar_production_qemu_image.img.sig "https://stable.release.flatcar-linux.net/amd64-usr/${VER}/flatcar_production_qemu_image.img.sig"
curl -fsSL -o Flatcar_Image_Signing_Key.asc https://www.flatcar.org/security/image-signing-key/Flatcar_Image_Signing_Key.asc
gpg --batch --import Flatcar_Image_Signing_Key.asc
gpg --batch --verify flatcar_production_qemu_image.img.sig flatcar_production_qemu_image.img
sha256sum flatcar_production_qemu_image.img | tee flatcar_production_qemu_image.img.sha256
chmod 0444 flatcar_production_qemu_image.img flatcar_production_qemu_image.img.sig flatcar_production_qemu_image.img.sha256
echo "FLATCAR_VERSION=$VER"
EOF
```

Expected: `Good signature from "Flatcar Buildbot (Official Builds) <buildbot@flatcar-linux.org>"` (key ID `E25D9AED0593B34A`); prints `FLATCAR_VERSION=<x.y.z>` and a SHA-256. Record the exact version, URL, SHA-256, and key ID in `infra/flatcar/README.md` (do not change the verified image afterward).

- [ ] **Step 2: Author secret-free `registry.bu.yaml`**

Create `~/Documents/workspace/infra/flatcar/registry.bu.yaml` using the exact values below; replace `<contents of ~/.ssh/vmware.pub>` with the single public-key line from `cat ~/.ssh/vmware.pub` (no private key). Include no TLS key/cert contents and no `storage.filesystems` entry:

```yaml
variant: flatcar
version: 1.1.0

passwd:
  users:
    - name: core
      ssh_authorized_keys:
        - "<contents of ~/.ssh/vmware.pub>"

storage:
  directories:
    - path: /etc/registry/tls
      mode: 0700
    - path: /var/lib/registrydisk
      mode: 0755
  files:
    - path: /etc/hostname
      overwrite: true
      mode: 0644
      contents:
        inline: vmcent74docker.homelab.somemissing.info
    - path: /etc/hosts
      overwrite: true
      mode: 0644
      contents:
        inline: |
          127.0.0.1 localhost
          127.0.1.1 vmcent74docker.homelab.somemissing.info vmcent74docker
          ::1 localhost
    - path: /etc/flatcar/update.conf
      overwrite: true
      mode: 0420
      contents:
        inline: |
          REBOOT_STRATEGY=reboot
          LOCKSMITHD_REBOOT_WINDOW_START="Sun 03:00"
          LOCKSMITHD_REBOOT_WINDOW_LENGTH=1h

systemd:
  units:
    - name: var-lib-registrydisk.mount
      enabled: true
      contents: |
        [Unit]
        Description=Registry data disk (docker-data01)
        Before=local-fs.target

        [Mount]
        What=/dev/disk/by-uuid/adaa5ca2-6507-4de2-a232-35847a1d0efd
        Where=/var/lib/registrydisk
        Type=ext4
        Options=defaults

        [Install]
        WantedBy=local-fs.target
    - name: registry.service
      enabled: true
      contents: |
        [Unit]
        Description=Local OCI registry
        After=docker.service var-lib-registrydisk.mount
        Requires=docker.service var-lib-registrydisk.mount
        ConditionPathExists=/etc/registry/tls/registry.crt
        ConditionPathExists=/etc/registry/tls/registry.key

        [Service]
        TimeoutStartSec=0
        ExecStartPre=-/usr/bin/docker rm -f registry
        ExecStart=/usr/bin/docker run --name registry --log-driver=journald -p 443:5000 -v /var/lib/registrydisk/volumes/registry/_data:/var/lib/registry -v /etc/registry/tls/registry.crt:/certs/registry.crt:ro -v /etc/registry/tls/registry.key:/certs/registry.key:ro -e REGISTRY_STORAGE_DELETE_ENABLED=true -e REGISTRY_HTTP_TLS_CERTIFICATE=/certs/registry.crt -e REGISTRY_HTTP_TLS_KEY=/certs/registry.key registry:2@sha256:a3d8aaa63ed8681a604f1dea0aa03f100d5895b6a58ace528858a7b332415373
        ExecStop=-/usr/bin/docker stop registry
        ExecStopPost=-/usr/bin/docker rm -f registry
        Restart=always
        RestartSec=5s

        [Install]
        WantedBy=multi-user.target
    - name: node-exporter.service
      enabled: true
      contents: |
        [Unit]
        Description=Prometheus node exporter
        After=docker.service network-online.target
        Wants=network-online.target
        Requires=docker.service

        [Service]
        TimeoutStartSec=0
        ExecStartPre=-/usr/bin/docker rm -f node-exporter
        ExecStart=/usr/bin/docker run --name node-exporter --network host --log-driver=journald -v /proc:/host/proc:ro -v /sys:/host/sys:ro -v /:/host:ro,rslave quay.io/prometheus/node-exporter:v1.13.1@sha256:011e2d12c5bff759b90804bda642664775d7b4b127bf5148539bb82d3f590bb7 --path.procfs=/host/proc --path.sysfs=/host/sys --path.rootfs=/host
        ExecStop=-/usr/bin/docker stop node-exporter
        ExecStopPost=-/usr/bin/docker rm -f node-exporter
        Restart=always
        RestartSec=5s

        [Install]
        WantedBy=multi-user.target
```

- [ ] **Step 3: Validate Butane, transpile, and assert the Ignition contract**

```bash
cd ~/Documents/workspace/infra/flatcar
! grep -q 'PRIVATE KEY' registry.bu.yaml
yq -o=json registry.bu.yaml | jq -e '.variant == "flatcar" and .version == "1.1.0"' >/dev/null
yq -o=json registry.bu.yaml | jq -e '.storage | has("filesystems") | not' >/dev/null
yq -o=json registry.bu.yaml | jq -e '[.systemd.units[].name] | sort == ["node-exporter.service","registry.service","var-lib-registrydisk.mount"]' >/dev/null
yq -o=json registry.bu.yaml | jq -e '.systemd.units[] | select(.name == "var-lib-registrydisk.mount") | .contents | contains("Where=/var/lib/registrydisk")' >/dev/null
yq -o=json registry.bu.yaml | jq -e '.systemd.units[] | select(.name == "registry.service") | .contents | contains("registry:2@sha256:a3d8aaa63ed8681a604f1dea0aa03f100d5895b6a58ace528858a7b332415373")' >/dev/null
yq -o=json registry.bu.yaml | jq -e '.systemd.units[] | select(.name == "registry.service") | .contents | contains("ConditionPathExists=/etc/registry/tls/registry.key")' >/dev/null
yq -o=json registry.bu.yaml | jq -e '.systemd.units[] | select(.name == "node-exporter.service") | .contents | contains("quay.io/prometheus/node-exporter:v1.13.1@sha256:011e2d12c5bff759b90804bda642664775d7b4b127bf5148539bb82d3f590bb7")' >/dev/null
podman run --rm -i quay.io/coreos/butane:release --strict < registry.bu.yaml > registry.ign
jq -e '(.ignition.version | startswith("3.")) and ([.storage.files[].path] | index("/etc/hostname")) != null and ([.systemd.units[].name] | index("registry.service")) != null and (has("storage") and (.storage | has("filesystems") | not))' registry.ign
```

Expected: all commands exit 0; Butane emits Ignition JSON with strict validation; no key material or `filesystems` entry.

- [ ] **Step 4: Author `provision-vmflatregistry01.sh`**

Create an executable POSIX/bash script that refuses to run unless root and fails if domain `vmflatregistry01` or LV `volume01/vmflatregistry01` already exists. It must read `MAC` from env (required; validate `^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$`), check the verified image and `.sha256` (`sha256sum -c`), check `/var/lib/libvirt/flatcar/vmflatregistry01/ignition.json` exists, create 20 GiB thin LV with `lvcreate -V 20G -n vmflatregistry01 volume01/vms`, convert with `qemu-img convert -O raw -p /var/lib/libvirt/flatcar/images/flatcar_production_qemu_image.img /dev/volume01/vmflatregistry01`, and define (do not start) the domain with:

```bash
virt-install --connect qemu:///system \
  --name vmflatregistry01 \
  --memory 4096 --vcpus 2 \
  --machine q35 --cpu host-passthrough --os-variant unknown \
  --features acpi=on \
  --controller=scsi,model=virtio-scsi \
  --disk path=/dev/volume01/vmflatregistry01,bus=scsi,discard=unmap,cache=writeback,io=threads \
  --network network=host-lan,model=virtio,mac="$MAC" \
  --graphics none --sound none --redirdev none --input none --controller type=usb,model=none \
  --import --noreboot --noautoconsole \
  --qemu-commandline="-fw_cfg name=opt/org.flatcar-linux/config,file=/var/lib/libvirt/flatcar/vmflatregistry01/ignition.json"
```

The script must not attach `docker-data01`, start the VM, enable autostart, or print/modify secrets. Verify syntax and required content:

```bash
chmod +x ~/Documents/workspace/infra/flatcar/provision-vmflatregistry01.sh
sh -n ~/Documents/workspace/infra/flatcar/provision-vmflatregistry01.sh
grep -q 'opt/org.flatcar-linux/config' ~/Documents/workspace/infra/flatcar/provision-vmflatregistry01.sh
! grep -q 'docker-data01' ~/Documents/workspace/infra/flatcar/provision-vmflatregistry01.sh
grep -q 'acpi=on' ~/Documents/workspace/infra/flatcar/provision-vmflatregistry01.sh
```

Expected: exit 0; no `docker-data01` reference in the provisioning script.

- [ ] **Step 5: Copy Ignition to NAS and write the runbook**

```bash
ssh nas 'sudo install -o root -g libvirt-qemu -m 0640 /mnt/exports/files/workspace/infra/flatcar/registry.ign /var/lib/libvirt/flatcar/vmflatregistry01/ignition.json'
ssh nas 'sudo -u libvirt-qemu test -r /var/lib/libvirt/flatcar/vmflatregistry01/ignition.json && echo IGNITION_READABLE'
jq -e '.systemd.units | map(.name) | index("registry.service") != null' <(ssh nas 'sudo cat /var/lib/libvirt/flatcar/vmflatregistry01/ignition.json')
```

Expected: `IGNITION_READABLE`; jq exit 0. If `/mnt/exports/files/workspace` is not the NAS mount, use the corresponding shared path; never copy secret material.

Write `infra/flatcar/README.md` with: exact Flatcar version/URL/SHA-256/signing key ID; node-exporter image digest; registry image digest; data LV UUID/mount path; copy commands above; **decision: no separate temporary-MAC preflight boot** (cutover starts the new VM with its production MAC only after the old VM is shut off and the data disk is moved, verifies Ignition/units, and rolls back to the old VM if needed); key/cert staging and copy procedure; baseline/verification commands; rollback procedure; web02 certbot acceptance/expiry note; soak requirement. Ensure README contains no key/secret.

---

### Task 4: Stage TLS and create (but do not boot) `vmflatregistry01`

**Files:**
- Local staging: `$HOME/.cache/vmflatregistry01-tls/registry.crt` and `registry.key` (mode 0700 dir / 0600 files)
- NAS: new domain `vmflatregistry01`, new OS LV `volume01/vmflatregistry01`
- Reference: `~/Documents/workspace/infra/k8s/registry/registry.crt`, old VM cert paths, `infra/flatcar/README.md`

**Interfaces:**
- Consumes: old VM still running with `/etc/pki/tls/certs/registry.crt` and `/etc/pki/tls/private/registry.key`; verified `provision-vmflatregistry01.sh` and Ignition (Task 3); old registry baseline data.
- Produces: root-only local TLS staging verified against repo cert/fingerprint; defined shut-off domain `vmflatregistry01` with OS disk only, MAC `00:15:5d:00:e2:0a`, no data disk, no autostart; recorded registry catalog/tag baseline. Old VM remains running.

- [ ] **Step 1: Pre-cutover checks and registry baseline**

```bash
ssh nas 'sudo virsh domstate vmcentdocker01'
ssh docker 'docker ps --format "{{.Names}}" | grep -qx webhook-dyn-dnsimple && echo OLD_WEBHOOK_RUNNING'
ssh nas 'pgrep -af "lvm-backup|wyng" || true'
```

Expected: old domain `running`; `OLD_WEBHOOK_RUNNING`; no `lvm-backup`/`wyng` output (wait for any active run before proceeding). Record baseline with the existing cert:

```bash
CERT=~/Documents/workspace/infra/k8s/registry/registry.crt
BASE=/tmp/vmflatregistry01-baseline.txt
curl --cacert "$CERT" --resolve registry.apps.nickv.me:443:172.16.1.128 -fsS \
  'https://registry.apps.nickv.me/v2/_catalog?n=1000' | jq -r '.repositories[]' | sort > /tmp/registry-repos-pre.txt
COUNT=$(wc -l < /tmp/registry-repos-pre.txt)
TAGS=0
while IFS= read -r repo; do
  N=$(curl --cacert "$CERT" --resolve registry.apps.nickv.me:443:172.16.1.128 -fsS "https://registry.apps.nickv.me/v2/$repo/tags/list?n=1000" | jq '.tags | length')
  TAGS=$((TAGS + N))
done < /tmp/registry-repos-pre.txt
printf 'repos=%s tags=%s\n' "$COUNT" "$TAGS" | tee "$BASE"
test "$COUNT" -eq 88
test "$TAGS" -gt 0
regctl registry set registry.apps.nickv.me --cacert "$(cat "$CERT")" >/dev/null
for ref in webhook-dyn-dnsimple:latest nginxinc/nginx-unprivileged:1.31-alpine; do
  printf '%s %s\n' "$ref" "$(regctl manifest head "registry.apps.nickv.me/$ref")" >> "$BASE"
done
cat "$BASE"
```

Expected: `repos=88 tags=<recorded baseline>` (record exact values; if counts differ from prior expectations investigate before cutover).

- [ ] **Step 2: Extract TLS into private local staging without printing secrets**

```bash
install -d -m 0700 "$HOME/.cache/vmflatregistry01-tls"
install -m 0600 /dev/null "$HOME/.cache/vmflatregistry01-tls/registry.crt"
install -m 0600 /dev/null "$HOME/.cache/vmflatregistry01-tls/registry.key"
ssh docker 'cat /etc/pki/tls/certs/registry.crt' > "$HOME/.cache/vmflatregistry01-tls/registry.crt"
ssh docker 'cat /etc/pki/tls/private/registry.key' > "$HOME/.cache/vmflatregistry01-tls/registry.key"
chmod 0600 "$HOME/.cache/vmflatregistry01-tls/registry.crt" "$HOME/.cache/vmflatregistry01-tls/registry.key"
cmp "$HOME/.cache/vmflatregistry01-tls/registry.crt" "$HOME/Documents/workspace/infra/k8s/registry/registry.crt" && echo CERT_MATCHES_REPO
openssl x509 -in "$HOME/.cache/vmflatregistry01-tls/registry.crt" -noout -fingerprint -sha256
test "$(openssl x509 -in "$HOME/.cache/vmflatregistry01-tls/registry.crt" -noout -pubkey | sha256sum | awk '{print $1}')" = "$(openssl pkey -in "$HOME/.cache/vmflatregistry01-tls/registry.key" -pubout 2>/dev/null | sha256sum | awk '{print $1}')" && echo KEY_MATCHES_CERT
stat -c '%a %n' "$HOME/.cache/vmflatregistry01-tls" "$HOME/.cache/vmflatregistry01-tls/registry.crt" "$HOME/.cache/vmflatregistry01-tls/registry.key"
```

Expected: `CERT_MATCHES_REPO`; SHA-256 fingerprint `FF:A1:ED:78:6B:7A:6F:E7:BA:ED:89:D2:A3:AC:24:05:EB:28:73:52:1B:71:90:90:CE:12:94:A2:DC:3D:E1:92`; `KEY_MATCHES_CERT`; modes `700`, `600`, `600`. Never cat the key to the terminal.

- [ ] **Step 3: Run provisioning script to create LV and domain**

```bash
ssh nas 'sudo env MAC=00:15:5d:00:e2:0a /mnt/exports/files/workspace/infra/flatcar/provision-vmflatregistry01.sh'
ssh nas 'sudo virsh domstate vmflatregistry01; sudo virsh dominfo vmflatregistry01 | grep -E "State:|CPU\\(s\\):|Max memory:|Autostart:"'
ssh nas 'sudo virsh domblklist vmflatregistry01'
ssh nas 'sudo virsh dominfo vmcentdocker01 | grep -E "State:"; sudo virsh domblklist vmcentdocker01'
```

Expected: `vmflatregistry01` state `shut off`, 2 CPUs, memory `4194304 KiB`, `Autostart: disable`; `domblklist vmflatregistry01` shows only `sda /dev/volume01/vmflatregistry01` (no data disk); `vmcentdocker01` still `running` with `sda` + `sdz` data disk. Verify domain XML/NIC/fw_cfg/disk size:

```bash
ssh nas 'sudo virsh dumpxml vmflatregistry01' > /tmp/vmflatregistry01.xml
grep -q 'opt/org.flatcar-linux/config' /tmp/vmflatregistry01.xml
grep -q '00:15:5d:00:e2:0a' /tmp/vmflatregistry01.xml
grep -q '/dev/volume01/vmflatregistry01' /tmp/vmflatregistry01.xml
ssh nas 'sudo blockdev --getsize64 /dev/volume01/vmflatregistry01' | grep -qx '21474836480'
ssh nas 'sudo lvs -o lv_name,pool_lv,lv_size,data_percent volume01 | grep -E "vmflatregistry01|vms"'
```

Expected: all grep exit 0; size exactly `21474836480`; LV `vmflatregistry01` is in pool `vms` with 20.00g. Do not start either VM or attach data yet.

- [ ] **Step 4: Verify NAS Ignition readability/content and record pre-cutover readiness**

```bash
ssh nas 'sudo stat -c "%a %U:%G %n" /var/lib/libvirt/flatcar/vmflatregistry01/ignition.json'
ssh nas 'sudo -u libvirt-qemu test -r /var/lib/libvirt/flatcar/vmflatregistry01/ignition.json && echo IGNITION_READABLE'
ssh nas 'sudo cat /var/lib/libvirt/flatcar/vmflatregistry01/ignition.json' | jq -e '.systemd.units | map(.name) | sort == ["node-exporter.service","registry.service","var-lib-registrydisk.mount"]'
```

Expected: mode `640`, root/libvirt-qemu; `IGNITION_READABLE`; jq true. Append the date/version/baseline to `infra/flatcar/README.md` (no secrets). Do not start new VM; old VM remains serving and old container remains running.

---

### Task 5: Cut over registry VM and verify all client paths

**Files/Runtime:**
- NAS: shut off `vmcentdocker01`, detach `docker-data01` from it, attach to `vmflatregistry01`, start `vmflatregistry01`
- New VM: `/etc/registry/tls/{registry.crt,registry.key}`, start `registry.service`
- Workstation: `~/.ssh/known_hosts`, `~/.ssh/config` (`Host docker` → `User core`), cleanup local TLS staging after success
- Infra record: `~/Documents/workspace/infra/flatcar/README.md`

**Interfaces:**
- Consumes: verified `vmflatregistry01` (Task 4), staged cert/key + baseline (Task 4), live webhook route (Task 2); old VM untouched until success.
- Produces: running Flatcar host with same MAC/IP/hostname/TLS serving 38 GiB data at `/var/lib/registrydisk`; only `registry` and `node-exporter` containers; old VM stopped/defined with no data disk for soak; rollback path documented.

- [ ] **Step 1: Preconditions, stop old VM cleanly, and detach data disk**

Confirm no backup is running; disable old autostart before shutdown:

```bash
ssh nas 'pgrep -af "lvm-backup|wyng" || true'
ssh nas 'sudo virsh autostart --disable vmcentdocker01 || true'
ssh nas 'sudo virsh shutdown vmcentdocker01'
for i in $(seq 1 30); do
  st=$(ssh nas 'sudo virsh domstate vmcentdocker01' | tr -d '\r')
  [ "$st" = "shut off" ] && break
  sleep 2
done
ssh nas 'sudo virsh domstate vmcentdocker01'
ssh nas 'sudo virsh detach-disk vmcentdocker01 sdz --config'
ssh nas 'sudo virsh domblklist vmcentdocker01'
ssh nas 'sudo virsh attach-disk vmflatregistry01 /dev/volume-high/docker-data01 sdb --targetbus scsi --driver qemu --subdriver raw --cache writeback --io threads --config'
ssh nas 'sudo virsh domblklist vmflatregistry01'
```

Expected: old `domstate` `shut off`; old `domblklist` only `sda /dev/volume01/vmcentdocker01`; new `domblklist` has `sda /dev/volume01/vmflatregistry01` and `sdb /dev/volume-high/docker-data01`; old has no data disk. If detach target differs, use the exact data-disk target from `virsh domblklist vmcentdocker01` before detach; never attach while old VM is running.

- [ ] **Step 2: Start new VM, refresh SSH host keys, verify first boot/mount/node-exporter**

Remove stale host keys for the old root host before connecting:

```bash
ssh-keygen -R vmcent74docker.homelab.somemissing.info
ssh-keygen -R 172.16.1.128
ssh-keygen -R vmcent74docker || true
ssh nas 'sudo virsh start vmflatregistry01'
for i in $(seq 1 60); do
  if ssh -i ~/.ssh/vmware -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=3 core@172.16.1.128 'true' 2>/dev/null; then break; fi
  sleep 2
done
for i in $(seq 1 30); do
  if ssh -i ~/.ssh/vmware core@172.16.1.128 'systemctl is-active --quiet node-exporter && curl -fsS http://127.0.0.1:9100/metrics >/dev/null' 2>/dev/null; then break; fi
  sleep 2
done
ssh -i ~/.ssh/vmware core@172.16.1.128 'hostnamectl --static; hostname -f; ip -4 -o addr show | grep "172.16.1.128/"; findmnt -no SOURCE,FSTYPE,TARGET /var/lib/registrydisk; ls -ld /etc/registry/tls; test ! -e /etc/registry/tls/registry.crt && test ! -e /etc/registry/tls/registry.key && echo TLS_NOT_YET_PRESENT; systemctl is-enabled registry node-exporter var-lib-registrydisk.mount; systemctl is-active node-exporter; systemctl is-active registry || true; docker ps --format "{{.Names}}"; curl -fsS http://127.0.0.1:9100/metrics | grep -m1 "^node_uname_info"'
```

Expected: hostname `vmcent74docker.homelab.somemissing.info`; IP includes `172.16.1.128/24`; `/dev/sdb1 ext4 /var/lib/registrydisk` mounted; `/etc/registry/tls` mode `drwx------`; `TLS_NOT_YET_PRESENT`; `registry`, `node-exporter`, mount unit enabled; node-exporter active; registry inactive due missing cert/key condition; `docker ps` shows only `node-exporter`; node_uname_info emitted. Inspect `journalctl -b -u registry --no-pager | tail -20` if registry unexpectedly started; stop before continuing.

```bash
ssh -i ~/.ssh/vmware core@172.16.1.128 'sudo docker pull registry:2@sha256:a3d8aaa63ed8681a604f1dea0aa03f100d5895b6a58ace528858a7b332415373'
```

Expected: pull succeeds and image digest matches. If boot fails before this point, rollback: `virsh destroy vmflatregistry01` (if running), detach `sdb` from `vmflatregistry01` (`virsh detach-disk vmflatregistry01 sdb --config`), reattach `/dev/volume-high/docker-data01` to `vmcentdocker01` at `sdz` with the same `virsh attach-disk` options, `virsh start vmcentdocker01`, and verify old registry. Keep old VM defined.

- [ ] **Step 3: Copy TLS cert/key via stdin, verify permissions/ownership, start registry**

Use the staged files only; never put key content in argv or command output:

```bash
CERTKEY="$HOME/.cache/vmflatregistry01-tls"
ssh -i ~/.ssh/vmware core@172.16.1.128 'sudo install -o root -g root -m 0644 /dev/null /etc/registry/tls/registry.crt && sudo tee /etc/registry/tls/registry.crt >/dev/null' < "$CERTKEY/registry.crt"
ssh -i ~/.ssh/vmware core@172.16.1.128 'sudo install -o root -g root -m 0600 /dev/null /etc/registry/tls/registry.key && sudo tee /etc/registry/tls/registry.key >/dev/null' < "$CERTKEY/registry.key"
ssh -i ~/.ssh/vmware core@172.16.1.128 'sudo stat -c "%a %U:%G %n" /etc/registry/tls /etc/registry/tls/registry.crt /etc/registry/tls/registry.key'
ssh -i ~/.ssh/vmware core@172.16.1.128 'sudo cat /etc/registry/tls/registry.crt' | cmp - "$CERTKEY/registry.crt" && echo CERT_INSTALLED_MATCH
ssh -i ~/.ssh/vmware core@172.16.1.128 'sudo systemctl start registry; systemctl is-active registry; sudo docker ps --format "{{.Names}} {{.Image}}"'
```

Expected: mode/ownership `/etc/registry/tls` `700 root:root`, cert `644 root:root`, key `600 root:root`; `CERT_INSTALLED_MATCH`; `registry` active; `docker ps` shows only `registry` and `node-exporter`. Verify service logs and no old-host ports:

```bash
ssh -i ~/.ssh/vmware core@172.16.1.128 'journalctl -b -u registry --no-pager | tail -30'
for p in 22 443 9100 80 8080 514 601 5170; do
  if timeout 2 bash -c "</dev/tcp/172.16.1.128/$p" 2>/dev/null; then echo "open $p"; else echo "closed $p"; fi
done
```

Expected: journal no errors; `open 22`, `open 443`, `open 9100`; all `closed 80/8080/514/601/5170`.

- [ ] **Step 4: Verify registry TLS, catalog/tags parity, push/pull, and containerd pull**

```bash
CERT=~/Documents/workspace/infra/k8s/registry/registry.crt
curl --cacert "$CERT" --resolve registry.apps.nickv.me:443:172.16.1.128 -fsS -D /tmp/registry-headers.txt -o /dev/null https://registry.apps.nickv.me/v2/
grep -qi '^docker-distribution-api-version:' /tmp/registry-headers.txt && echo REGISTRY_V2_OK
echo | openssl s_client -connect 172.16.1.128:443 -servername registry.apps.nickv.me 2>/dev/null \
  | openssl x509 -noout -fingerprint -sha256
curl --cacert "$CERT" --resolve registry.apps.nickv.me:443:172.16.1.128 -fsS \
  'https://registry.apps.nickv.me/v2/_catalog?n=1000' | jq -r '.repositories[]' | sort > /tmp/registry-repos-post.txt
diff -u /tmp/registry-repos-pre.txt /tmp/registry-repos-post.txt
test "$(wc -l < /tmp/registry-repos-post.txt)" -eq 88 && echo REPO_COUNT_OK
```

Expected: `REGISTRY_V2_OK`; fingerprint exactly `FF:A1:ED:78:6B:7A:6F:E7:BA:ED:89:D2:A3:AC:24:05:EB:28:73:52:1B:71:90:90:CE:12:94:A2:DC:3D:E1:92`; repo diff empty; `REPO_COUNT_OK`. Verify tag count matches `/tmp/vmflatregistry01-baseline.txt` (repeat the tag-count loop against the new registry; it must equal the recorded baseline), and test a scratch tag push/pull then delete it without changing the production catalog:

```bash
regctl registry set registry.apps.nickv.me --cacert "$(cat "$CERT")" >/dev/null
regctl image copy registry.apps.nickv.me/webhook-dyn-dnsimple@sha256:eb6c41666831897c9a7104539076ec192a595126e172fc3e20ac23aac8e0a6d0 \
  registry.apps.nickv.me/webhook-dyn-dnsimple:cutover-smoke
regctl manifest head registry.apps.nickv.me/webhook-dyn-dnsimple:cutover-smoke
D=$(regctl image digest registry.apps.nickv.me/webhook-dyn-dnsimple:cutover-smoke)
regctl tag delete registry.apps.nickv.me/webhook-dyn-dnsimple:cutover-smoke
regctl manifest delete "registry.apps.nickv.me/webhook-dyn-dnsimple@$D"
curl --cacert "$CERT" --resolve registry.apps.nickv.me:443:172.16.1.128 -fsS \
  'https://registry.apps.nickv.me/v2/_catalog?n=1000' | jq -r '.repositories[]' | sort > /tmp/registry-repos-post-clean.txt
diff -u /tmp/registry-repos-pre.txt /tmp/registry-repos-post-clean.txt && echo CATALOG_CLEAN
```

Expected: scratch tag head returns digest; delete succeeds; `CATALOG_CLEAN`; repo count/tag count unchanged. Then verify containerd can pull the digest from this registry with a short-lived pod:

```bash
kubectl -n default delete pod registry-pull-smoke --ignore-not-found
kubectl -n default run registry-pull-smoke --restart=Never --image=registry.apps.nickv.me/webhook-dyn-dnsimple@sha256:eb6c41666831897c9a7104539076ec192a595126e172fc3e20ac23aac8e0a6d0 --image-pull-policy=Always --command -- /bin/sh -c 'exit 0'
kubectl -n default wait --for=jsonpath='{.status.phase}'=Succeeded pod/registry-pull-smoke --timeout=2m
kubectl -n default delete pod registry-pull-smoke
```

Expected: pod reaches `Succeeded`; delete succeeds.

- [ ] **Step 5: Verify node-exporter/Prometheus target, update settings, hostname/SSH, and webhook still healthy**

```bash
curl -fsS http://172.16.1.128:9100/metrics | grep -m1 '^node_uname_info'
kubectl -n monitoring port-forward svc/prometheus-ext 19090:9090 >/tmp/prom-pf.log 2>&1 &
PF=$!
sleep 2
curl -fsS --get --data-urlencode 'query=up{instance="vmcent74docker.homelab.somemissing.info:9100"}' http://127.0.0.1:19090/api/v1/query \
  | jq -e '.data.result[0].value[1] == "1"'
curl -fsS --get --data-urlencode 'query=node_uname_info{instance="vmcent74docker.homelab.somemissing.info:9100"}' http://127.0.0.1:19090/api/v1/query \
  | jq -e '.data.result | length >= 1'
kill "$PF"
ssh -i ~/.ssh/vmware core@172.16.1.128 'sudo systemctl is-active update-engine locksmithd; sudo grep -E "REBOOT_STRATEGY|LOCKSMITHD_REBOOT_WINDOW" /etc/flatcar/update.conf; hostname -f; df -h /'
```

Expected: `node_uname_info` lines; both PromQL jq tests true; `update-engine`/`locksmithd` active; update.conf has `REBOOT_STRATEGY=reboot` and Sunday 03:00/1h values; hostname FQDN; root fs grown (~20 GiB available/used). Update workstation SSH config to point the alias at `core` and verify login; keep key and hostname:

```bash
# Edit ~/.ssh/config: in the `Host docker` block change only `User root` to `User core`
ssh docker 'hostname -f; id -un'
ssh docker 'sudo docker ps --format "{{.Names}}"'
```

Expected: `id -un` is `core`; hostname is `vmcent74docker.homelab.somemissing.info`; containers are only `registry` and `node-exporter`. Verify webhook still works after registry cutover (the pod remains running and digest is served by new registry; restart to exercise pull path):

```bash
curl -sS -o /dev/null -w '/nic/update -> %{http_code}\n' https://webhooks.somemissing.info/nic/update
curl -sS -o /dev/null -w '/ -> %{http_code}\n' https://webhooks.somemissing.info/
kubectl -n default rollout restart deploy/webhook-dyn-dnsimple
kubectl -n default rollout status deploy/webhook-dyn-dnsimple --timeout=2m
curl -sS -o /dev/null -w '/nic/update -> %{http_code}\n' https://webhooks.somemissing.info/nic/update
```

Expected: 401, 404, rollout succeeds, 401. Trigger/observe OPNsense DynDNS success once more for both accounts and confirm pod logs show both hostnames. Record results and date in `infra/flatcar/README.md`; do not remove old OS LV or prune data until soak.

- [ ] **Step 6: Rollback procedure (only if any check in Steps 2–5 fails)**

Stop the new VM, detach its data disk, restore the old VM with the same data disk, and verify old registry and webhook before abandoning the cutover:

```bash
ssh nas 'sudo virsh shutdown vmflatregistry01'
# wait for domstate vmflatregistry01 == shut off; if it will not stop:
# ssh nas 'sudo virsh destroy vmflatregistry01'
ssh nas 'sudo virsh detach-disk vmflatregistry01 sdb --config'
ssh nas 'sudo virsh domblklist vmflatregistry01'
ssh nas 'sudo virsh attach-disk vmcentdocker01 /dev/volume-high/docker-data01 sdz --targetbus scsi --driver qemu --subdriver raw --cache writeback --io threads --config'
ssh nas 'sudo virsh start vmcentdocker01'
ssh nas 'sudo virsh domstate vmcentdocker01; sudo virsh domblklist vmcentdocker01'
```

Expected after rollback: `vmflatregistry01` shut off without data disk; `vmcentdocker01` running with data disk; old registry responds with the original cert and containers; webhook remains healthy in k8s. Never attach data disk to both. The new OS LV can remain stopped for debugging.

- [ ] **Step 7: Clean local TLS staging and confirm soak state after successful verification**

Only after Steps 2–5 pass:

```bash
rm -rf "$HOME/.cache/vmflatregistry01-tls"
ssh nas 'sudo virsh domstate vmcentdocker01; sudo virsh dominfo vmcentdocker01 | grep Autostart'
```

Expected: local staging directory gone; old domain `shut off` and `Autostart: disable` (do not start it or enable autostart). Do not remove old OS LV or prune data until soak.

---

### Task 6: Post-soak repository, router, and documentation cleanup

**Files:**
- Modify/delete Ansible repo `~/Documents/workspace/misc/ansible`: `lab.yml`, `vmcent74docker.yml` (delete), `log_shipping.yaml`, `metrics_exporter.yaml`, `hosts_down.yml`, `docs/hosts.md`, `docs/libvirt-vms.md`, `docs/unattended-upgrades.md`, `UPGRADE.md`, `apb11.sh`
- Modify router mirror files `~/Documents/workspace/infra/router/usr/local/etc/dnsmasq.conf.d/auto.conf` and `000_base.conf`; apply to router and reload dnsmasq
- Modify `~/Documents/workspace/infra/AGENTS.md`, `infra/backup-topology.md`
- Delete selected retired scripts under `~/Documents/workspace/infra/docker/` (not git commit; preserve unrelated dirty changes)
- Keep `vmubtkube-a` and DNS IaC untouched; keep web02 entries/assets until web02's own cleanup

**Interfaces:**
- Consumes: soak completed / owner go-ahead; running `vmflatregistry01` verified; webhook verified; old VM stopped and data disk attached to new VM.
- Produces: no active Ansible/router/infra references to old docker host; stale CNAME cleanup applied; docs record Flatcar registry backup; old VM remains defined/stopped for Task 7.

- [ ] **Step 1: Soak precondition and external-state check**

Confirm with owner that the agreed soak has elapsed. Verify new host and webhook are live and old VM remains stopped without data disk:

```bash
curl -fsS --cacert ~/Documents/workspace/infra/k8s/registry/registry.crt --resolve registry.apps.nickv.me:443:172.16.1.128 \
  https://registry.apps.nickv.me/v2/_catalog?n=1000 | jq '.repositories | length'
curl -sS -o /dev/null -w '%{http_code}\n' https://webhooks.somemissing.info/nic/update
ssh nas 'sudo virsh domstate vmcentdocker01; sudo virsh dominfo vmcentdocker01 | grep Autostart; sudo virsh domblklist vmcentdocker01'
```

Expected: catalog count `88`; webhook status `401`; old domain `shut off`, `Autostart: disable`, only OS disk (no `docker-data01`). Confirm web02 certbot acceptance/sequence: do not delete web02 files; if web02 still runs, note that its renewal depends on TXT hook until web02 cleanup and record owner acceptance; `web.apps.somemissing.info` cert expiration is 2027-02-04.

- [ ] **Step 2: Ansible repo cleanup**

On a branch from `master` in `~/Documents/workspace/misc/ansible`:

- `lab.yml`: remove/comment out the `docker:` host block (lines with `docker`, `ansible_user: root`, `ansible_host: vmcent74docker...`, `unattended_upgrades_auto_reboot`, `systemd_runtime_watchdog_sec`); leave `web02`.
- `git rm vmcent74docker.yml`.
- Remove `- docker` from `log_shipping.yaml` and `metrics_exporter.yaml`; remove `- vmcent74docker` from `hosts_down.yml`; leave `web02` and other hosts.
- `docs/hosts.md`: remove `docker` active row; replace `## docker and web02` heading/body with `## web02` and drop docker bullets; update the header note that mentions `vmcent74docker`; note the registry is a Flatcar VM (`vmflatregistry01`) outside Ansible; list old `vmcentdocker01` as powered off/retired.
- `docs/libvirt-vms.md`: remove docker from watchdog/virtio/host lists; add that `vmflatregistry01` is the Flatcar registry VM managed outside Ansible (with the old `vmcentdocker01` retired).
- `docs/unattended-upgrades.md`: remove docker from the host list (keep web02).
- `UPGRADE.md`: change Python 3.6 target notes to `web02` only (remove docker references at the host table/plan/presence notes); update any docker-specific instructions.
- `apb11.sh`: update the Python 3.6 comment to mention `web02` only.
- Do not touch `files/piiot/registry.apps.nickv.me.crt`.

Verify and commit explicit paths (do not `git add -A`):

```bash
git grep -n 'vmcent74docker\|\bdocker\b' -- lab.yml log_shipping.yaml metrics_exporter.yaml hosts_down.yml docs/hosts.md docs/libvirt-vms.md docs/unattended-upgrades.md UPGRADE.md apb11.sh
ansible-inventory -i lab.yml --graph 2>/dev/null | grep -w docker && echo STILL_PRESENT || echo GONE
git add lab.yml log_shipping.yaml metrics_exporter.yaml hosts_down.yml docs/hosts.md docs/libvirt-vms.md docs/unattended-upgrades.md UPGRADE.md apb11.sh
git commit -m "Retire docker VM from Ansible inventory"
```

Expected: `GONE`; remaining `docker` matches are only generic/community references, not the host; commit succeeds (deletion already staged by `git rm`).

- [ ] **Step 3: Router dnsmasq CNAME cleanup (OPNsense)**

Edit local mirror files:
- `~/Documents/workspace/infra/router/usr/local/etc/dnsmasq.conf.d/auto.conf`: delete lines for `telegraf.apps.somemissing.info` and `stats.apps.somemissing.info` pointing at `vmcent74docker`.
- `~/Documents/workspace/infra/router/usr/local/etc/dnsmasq.conf.d/000_base.conf`: delete `cname=jellyfin.apps.somemissing.info,vmcent74docker...`; **keep** `address=/registry.apps.nickv.me/172.16.1.128` and all live CNAMEs.

Apply the edited files to the router through the existing OPNsense workflow and reload dnsmasq. Verify:

```bash
dig @172.16.3.254 telegraf.apps.somemissing.info +short
dig @172.16.3.254 stats.apps.somemissing.info +short
dig @172.16.3.254 jellyfin.apps.somemissing.info +short
dig @172.16.3.254 registry.apps.nickv.me +short
dig @172.16.3.254 webhooks.somemissing.info +short
```

Expected: first three empty; `registry.apps.nickv.me` returns `172.16.1.128`; `webhooks.somemissing.info` resolves. Leave OPNsense custom `dyndns2` accounts (`clmb.dyn.nickv.me`, `somemissing.info`), `freedns`, and DNS IaC untouched.

- [ ] **Step 4: Infra docs and retired script cleanup**

Update `~/Documents/workspace/infra/AGENTS.md`: replace `vmcent74docker` Alma/Docker active-host references with the Flatcar registry host; note `infra/flatcar/` scripts and that the registry host is not Ansible-managed. Update `~/Documents/workspace/infra/backup-topology.md`: replace `vmcentdocker01` registry entry with `vmflatregistry01` (20 GiB OS + existing 250 GiB `docker-data01`, wyng 4h), leaving the note that old data-disk folders are pruned after soak.

Delete only the retired scripts under `~/Documents/workspace/infra/docker/` (leave unrelated dirty changes such as `99_edgerouter_exporter.sh`, `etc/prometheus.yml`, `rtorrent/*`, and do not run `git add -A` or reset):

```bash
cd ~/Documents/workspace/infra/docker
rm -f 4_registry.sh 10_traefik.sh 30_fluentd-syslog.sh 31_fluentd-tcp.sh 82_prometheus.sh 99_cadvisor.sh 99_ping_exporter.sh 99_webhook_dyn_dnsimple.sh 99_webhook_sleep_as_android.sh 99_webhook_txt_dnsimple.sh
git status --short
```

Expected: named scripts removed; unrelated existing modifications/untracked files remain visible unchanged. Verify `rg -n 'vmcent74docker|webhook-dyn-dnsimple|webhook-txt-dnsimple' /home/nick/Documents/workspace/infra/AGENTS.md /home/nick/Documents/workspace/infra/backup-topology.md /home/nick/Documents/workspace/infra/router || true` shows only intentional historical/registry references (no active routing to old host). Confirm `git -C ~/Documents/workspace/infra/k8s-manifests/vmubtkube-a status --short` has no unintended changes to `proxy_webhooks.yaml`, `webhook-dyn-dnsimple.yaml`, `prometheus-ext.yaml`, or `thanos/`.

---

### Task 7: Remove old VM OS disk and prune old Docker data after soak

**Files/Runtime:**
- NAS: undefine `vmcentdocker01` (no storage removal), remove old OS LV `volume01/vmcentdocker01` and its `.tick/.tock` snapshots; keep `volume-high/docker-data01`
- New VM: remove old Docker directories/other volumes from `/var/lib/registrydisk` except `volumes/registry` (and `lost+found`); fstrim; restart registry
- Verification: final registry/webhook/node-exporter/wyng checks and README update

**Interfaces:**
- Consumes: Task 6 cleanup complete; soak complete and explicit owner go-ahead; old VM stopped, autostart disabled, no data disk; new host healthy; verified wyng backup including `vmflatregistry01` and `docker-data01`.
- Produces: old domain and OS LV/snapshots gone; old Docker root/volumes removed; only registry data remains; all final checks passing.

- [ ] **Step 1: Explicit confirmation and backup/session check**

Get explicit owner confirmation that the soak and irreversible cleanup are approved. Confirm old domain is still shut off without data disk and new backup sessions exist for the new OS LV and data disk (inspect `lvm-backup`/wyng backup directories or logs; do not delete old snapshots until confirmed). Also confirm web02 certbot consequence is accepted/sequenced. Record confirmation date and backup evidence in `infra/flatcar/README.md`.

```bash
ssh nas 'sudo virsh domstate vmcentdocker01; sudo virsh dominfo vmcentdocker01 | grep -E "State:|Autostart:"; sudo virsh domblklist vmcentdocker01'
ssh nas 'sudo lvs -o lv_name,pool_lv,lv_size,data_percent volume01 volume-high/thigh'
```

Expected: old `shut off`, autostart disabled, no data disk; LV list includes `vmflatregistry01` in `volume01/vms` and `docker-data01` in `volume-high/thigh`.

- [ ] **Step 2: Backup old domain XML, undefine it, and remove old OS LV/snapshots**

```bash
ssh nas 'sudo virsh dumpxml vmcentdocker01 | sudo tee /root/vmcentdocker01-final.xml >/dev/null'
ssh nas 'sudo virsh undefine vmcentdocker01'
ssh nas 'sudo virsh dominfo vmcentdocker01 2>&1 || true'
ssh nas 'sudo lvs --noheadings -o lv_name,pool_lv,lv_attr volume01 | sed -n "/vmcentdocker01/p"'
```

Expected: undefine succeeds; `dominInfo` says domain not found; `lvs` lists old OS LV and any `.tick`/`.tock` snapshots (`vmcentdocker01`/`vmcentdocker01.tick`/`vmcentdocker01.tock`) with thin attributes and pool `vms`. Confirm no `lvm-backup`/`wyng` process is running, then remove each listed old volume explicitly (never use a wildcard and never match `vmflatregistry01` or `docker-data01`):

```bash
ssh nas 'pgrep -af "lvm-backup|wyng" || true'
# Repeat for each exact name shown by lvs above (snapshots first, then origin):
ssh nas 'sudo lvremove -y /dev/volume01/vmcentdocker01.tick' 2>/dev/null || true
ssh nas 'sudo lvremove -y /dev/volume01/vmcentdocker01.tock' 2>/dev/null || true
ssh nas 'sudo lvremove -y /dev/volume01/vmcentdocker01'
ssh nas 'sudo lvs -o lv_name,pool_lv,lv_size volume01 volume-high/thigh | grep -E "vmcentdocker01|docker-data01" || true'
```

If snapshot shells have different exact names, remove each listed `vmcentdocker01*` snapshot explicitly by full `/dev/volume01/<name>` path; never use a wildcard and never remove `volume-high/docker-data01`. Verify old OS volume is gone and data disk remains, and `virsh list --all` no longer includes `vmcentdocker01`.

- [ ] **Step 3: Prune old Docker directories/volumes on `docker-data01` and fstrim**

Stop registry briefly on the new VM, list candidates, remove everything on the data disk except `volumes/registry` and `lost+found`, then restart registry and verify:

```bash
ssh docker 'sudo systemctl stop registry'
ssh docker 'sudo find /var/lib/registrydisk -mindepth 1 -maxdepth 1 ! -name volumes ! -name lost+found -printf "%f\n"; sudo find /var/lib/registrydisk/volumes -mindepth 1 -maxdepth 1 ! -name registry -printf "%f\n"'
ssh docker 'sudo find /var/lib/registrydisk -mindepth 1 -maxdepth 1 ! -name volumes ! -name lost+found -exec rm -rf -- {} +'
ssh docker 'sudo find /var/lib/registrydisk/volumes -mindepth 1 -maxdepth 1 ! -name registry -exec rm -rf -- {} +'
ssh docker 'sudo fstrim -v /var/lib/registrydisk || true; sudo df -h /var/lib/registrydisk; sudo lvs -o lv_name,data_percent volume-high/thigh | grep docker-data01'
ssh docker 'sudo systemctl start registry; systemctl is-active registry; sudo docker ps --format "{{.Names}}"'
```

Expected: first list shows only old Docker dirs/volumes (e.g. `containers`, `image`, `overlay2`, `prometheus-data`, `selfoss`, `jellyfin-data2`, etc.), no `volumes`/`lost+found` removed; second list shows only old volume names under `volumes` (not `registry`); removal succeeds; fstrim/df report space; registry active; `docker ps` shows only `registry` and `node-exporter`.

Verify catalog/tag parity and registry TLS after prune; re-run the clean push/pull smoke test and verify no old Docker dirs remain:

```bash
curl -fsS --cacert ~/Documents/workspace/infra/k8s/registry/registry.crt --resolve registry.apps.nickv.me:443:172.16.1.128 \
  'https://registry.apps.nickv.me/v2/_catalog?n=1000' | jq '.repositories | length'
ssh docker 'sudo find /var/lib/registrydisk -mindepth 1 -maxdepth 1 -printf "%f\n" | sort'
test "$(curl -fsS --cacert ~/Documents/workspace/infra/k8s/registry/registry.crt --resolve registry.apps.nickv.me:443:172.16.1.128 'https://registry.apps.nickv.me/v2/_catalog?n=1000' | jq '.repositories | length')" -eq 88
```

Expected: count `88`; top-level data disk entries include `lost+found`, `volumes` (and no old Docker root dirs); `volumes` contains only `registry`; registry TLS/fingerprint unchanged; catalog count 88.

- [ ] **Step 4: Final checks and records**

```bash
curl -sS -o /dev/null -w 'registry v2 -> %{http_code}\n' --cacert ~/Documents/workspace/infra/k8s/registry/registry.crt --resolve registry.apps.nickv.me:443:172.16.1.128 https://registry.apps.nickv.me/v2/
for p in /nic/update /; do curl -sS -o /dev/null -w "webhook $p -> %{http_code}\n" "https://webhooks.somemissing.info$p"; done
ssh docker 'hostname -f; id -un; sudo docker ps --format "{{.Names}}"; curl -fsS http://127.0.0.1:9100/metrics | grep -m1 "^node_uname_info"'
kubectl -n monitoring port-forward svc/prometheus-ext 19090:9090 >/tmp/prom-pf.log 2>&1 & PF=$!; sleep 2
curl -fsS --get --data-urlencode 'query=up{instance="vmcent74docker.homelab.somemissing.info:9100"}' http://127.0.0.1:19090/api/v1/query | jq -e '.data.result[0].value[1] == "1"'
kill "$PF"
ssh nas 'sudo virsh list --all; sudo lvs -o lv_name,pool_lv,lv_size | grep -E "vmflatregistry01|vmcentdocker01|docker-data01" || true'
```

Expected: registry v2 `200`; webhook `/nic/update` `401`, `/` `404`; hostname FQDN, user `core`, containers only `registry`/`node-exporter`, `node_uname_info` present; PromQL true; NAS shows `vmflatregistry01` running, no `vmcentdocker01`, `docker-data01` retained. Confirm wyng backup sessions for both `vmflatregistry01` and `docker-data01`; append final cleanup date/results (and confirmation that no secret material is in repos/staging) to `infra/flatcar/README.md`. No new git commits are needed in `vmubtkube-a` (webhook manifest/routes remain); verify `git status --short` is clean or only intended historical docs.

---

## Self-Review

- **Spec coverage:** Tasks 1–2 cover webhook migration and routing/rollback/consequences; Tasks 3–5 cover Flatcar artifacts, TLS staging, domain/data cutover, registry/node-exporter/client verification; Tasks 6–7 cover all cleanup lists and NAS disk destruction. No gaps against the spec's "What is left to the builder".
- **Type/name consistency:** `webhook-dyn-dnsimple-env` (ExternalSecret/Secret), `webhook-dyn-dnsimple` (Service/Deployment), `webhook-dyn-dnsimple-authentication`/`webhook-dyn-dnsimple-api-key` (Bitwarden), `var-lib-registrydisk.mount` + `/var/lib/registrydisk`, `registry:2@sha256:a3d8...`, `node-exporter:v1.13.1@sha256:011e...` are used consistently across tasks and match the spec after the systemd path correction.
- **Review Focus coverage:** Each of the eight listed failure modes has an explicit assertion/verification step in its owning task; no review focus item is only prose.
- **Proportion:** The plan carries task boundaries, commands/assertions, and exact policy values rather than full file-body transcripts; YAML/Butane snippets are limited to the values that cannot be inferred from the spec.
