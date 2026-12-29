# Istio sidecar runbook

Every mesh pod has its own Envoy (`istio-proxy`). It gives the pod a mesh
identity from its ServiceAccount and enforces the `AuthorizationPolicies` for
all captured inbound traffic, including traffic from pods on the same node.

Ambient mode did not check same-node traffic, and its capture could fail open.
[`istio-ambient-runbook.md`](istio-ambient-runbook.md) is its history.

**Rule: a pod that should be in the mesh never runs outside it.** If injection
fails, the pod is blocked. Do not work around a blocked pod. Repair the
injection.

## Move from ambient

The move has three pull requests. Each one converges without manual steps.

1. **Prepare.** Sets the injection defaults and gives pod-IP clients a mesh
   identity. Nothing restarts except istiod.
2. **Switch the workloads.** New pods get a sidecar. ztunnel and istio-cni stay,
   so a pod that did not restart yet stays in ambient. The CloudNativePG operator
   also stays in ambient: with a sidecar it cannot call the status port of an
   ambient instance by pod IP, and the database rollout would stop.
3. **Remove ambient.** Moves the operator, deletes ztunnel and istio-cni.

Merge step 3 only when the operator is the last pod in ambient and all clusters
are healthy:

```sh
kubectl get pods -A -o json | jq -r '.items[]
  | select(.metadata.annotations["ambient.istio.io/redirection"] == "enabled")
  | select(.status.phase == "Running" or .status.phase == "Pending")
  | "\(.metadata.namespace)/\(.metadata.name)"'
# Expected: only cnpg-system/cnpg-controller-manager-...
kubectl get clusters.postgresql.cnpg.io -A
# Expected: every cluster "Cluster in healthy state"
```

`IstioPodWithoutSidecar` also reports the pods that did not restart.

### If a pod did not restart

This is not expected: step 2 changes every pod template. This command restarts
only the workloads that still have ambient pods. The operator and the databases
are not in it.

```sh
kubectl get pods -A -o json | jq -r '.items[]
  | select(.metadata.annotations["ambient.istio.io/redirection"] == "enabled")
  | .metadata.namespace as $ns | (.metadata.ownerReferences // [])[]
  | if .kind == "ReplicaSet" then "\($ns) deployment/\(.name | sub("-[a-z0-9]+$"; ""))"
    elif .kind == "StatefulSet" or .kind == "DaemonSet" then "\($ns) \(.kind | ascii_downcase)/\(.name)"
    else empty end' \
  | sort -u | grep -v '^cnpg-system ' \
  | while read -r ns workload; do kubectl -n "$ns" rollout restart "$workload"; done
```

For a database instance, delete the replica pod, wait until the cluster is
healthy, and then delete the primary pod.

## Add a workload

1. Give it its own ServiceAccount.
2. Add an `AuthorizationPolicy` with source `principals` and destination `ports`.
   The mesh-wide default deny (`istio-system/allow-nothing`) closes a workload
   without one. A workload with no inbound port needs none.
3. In a namespace with `istio-injection: enabled`, the pod gets a sidecar. In a
   mixed namespace (`default`, `monitoring`), add the pod label
   `sidecar.istio.io/inject: "true"`.
4. Name each Service port for its protocol: `http-`, `grpc-`, `tcp-`, or
   `https-`/`tls-` if the application has its own TLS. A port named `http` that
   carries TLS does not work.
5. If a client connects to the **pod IP** (Prometheus, the CloudNativePG operator,
   Thanos, NATS), add the port to `mesh-direct` in `istio-mesh-direct.yaml`.
   Without it, the client's sidecar passes the connection on without a mesh
   identity, and a policy with principals rejects it.

### Network policy

One policy layer for each workload:

| Workload | AuthorizationPolicy | NetworkPolicy |
|---|---|---|
| Mesh, only mesh clients | `principals` + `ports` | None |
| Mesh, port open to the LAN | A rule with `ports` and no source for that port | None |
| Mesh, no inbound port | None, the default deny closes it | None |
| Mesh, must not reach other targets (`papra`) | As above | Egress only. Allow DNS and istiod 15012 |
| Not in the mesh | None | The only layer |

Do not use IP addresses in an `AuthorizationPolicy`. Do not weaken a policy to
make a client work: give the client an identity.

For traffic between services, use mesh identity and not application TLS or
credentials, unless the vendor requires them. README.md ("DNS zones and TLS")
has the rules for names, TLS and authentication of services that clients outside
the cluster use.

## What blocks a pod

| Failure | Result |
|---|---|
| istiod or the injector webhook does not answer | The API server rejects the pod (`failurePolicy: Fail`) |
| The webhook does not see the pod, or was deleted | `istio-require-sidecar` rejects the pod |
| `hostNetwork`, `sidecar.istio.io/inject: "false"`, or an annotation that excludes traffic | `istio-require-sidecar` rejects the pod |
| An application or debug container that is privileged or adds `NET_ADMIN`, `NET_RAW`, `SYS_ADMIN` or `ALL` | `istio-require-sidecar` rejects the pod or the debug container |
| An own `istio-init` or `istio-proxy` container | `istio-require-sidecar` rejects the pod |
| `istio-init` cannot set the iptables rules | The pod stays in `Init`, no application container starts |
| The proxy gets no certificate or configuration | The pod stays in `Init` |

`istio-require-sidecar` is the ValidatingAdmissionPolicy in
`istio-sidecar-admission.yaml`. The API server evaluates it itself, so it works
when istiod is down.

istiod runs outside the mesh and has two replicas. A pod can always start on a
node without other mesh pods.

`istio-init` sets the iptables rules, not istio-cni. It needs `NET_ADMIN` and
`NET_RAW`, but it depends on nothing on the node, and a failure stops the pod.
The rules are in the pod's network namespace and disappear with it. After a node
reboot the pod gets a new namespace, and `istio-init` runs again.

## What the sidecar does not cover

- **Inbound ports that are excluded**: Contour's Envoy 8080 and 8443,
  `weknora-frontend` 8443, and TCP 5140 (syslog) of the central collector. These
  ports are open to clients without a mesh identity. The clients' real addresses
  would be lost in the sidecar. `istio-require-sidecar` allows only these.
- **UDP**: syslog, and gossip between the Alertmanagers.
- **The sidecar's own ports**: 15020 (merged metrics and probes), 15021 (health)
  and 15090 (metrics).
- **A root process that changes its user to 1337.** The sidecar takes its traffic
  for its own and lets it out without a mesh identity, so a policy with
  principals rejects it. Admission sees only the user in the pod spec.
- **A new workload in a mixed namespace without the label.** Nothing knows that
  it should be in the mesh.

NATS client port 4222 is captured and its policy applies, but it has no mesh TLS
(`istio-authorizationpolicy-nats.yaml` has the reason).

## Things to know

- An application sees `127.0.0.6` as the client address, except on excluded
  ports. HTTP requests have the header `x-forwarded-client-cert` with the
  client's identity.
- Do not set `interceptionMode: TPROXY` to give the application the client's
  address. In Istio 1.32.2 the sidecar can then reuse the source port of a live
  client connection, and requests fail or hang for about 30 seconds
  ([istio/istio#62208](https://github.com/istio/istio/issues/62208)). In a test,
  0.5% of the HTTP requests failed, and none with `REDIRECT`.
- Requests: 5m CPU and 64 MiB for each pod. Limits: 1 CPU and 1 GiB. `istio-init`
  has the same values and does not add to them.
- The sidecar is a native sidecar. It starts before the application, stops after
  it, and does not keep a Job running.
- When CloudNativePG creates an instance, its `istio-proxy` restarts once. The
  bootstrap Job asks the proxy to stop. This is harmless.
- An istiod upgrade does not restart the sidecars. They get the new version when
  their pod restarts. `IstioProxyVersionSkew` reports sidecars that run another
  version than istiod for 24 hours. `kubectl rollout restart` the workloads, and
  use `kubectl cnpg restart <cluster>` for a database.
- `monitoring` and `thanos` send no traces: each scrape and each export of spans
  would make more spans. `papra` sends none because its egress policy blocks the
  collector.

## Diagnosis

**A pod is not created.** The event on its ReplicaSet, StatefulSet or DaemonSet
has the reason:

```sh
kubectl -n <namespace> get events --field-selector reason=FailedCreate
```

**Debug the network of a mesh pod.** `kubectl debug --profile=netadmin` and
`--profile=sysadmin` are rejected in a mesh pod. Use `kubectl debug node/<node>
--profile=sysadmin` and enter the pod's network namespace from there.

**A pod stays in `Init`.**

```sh
kubectl -n <namespace> logs <pod> -c istio-init
kubectl -n <namespace> logs <pod> -c istio-proxy
```

**A client is denied** (`RBAC: access denied`, a reset connection, or the alert
`IstioSidecarPolicyDenials`). The log of the destination has one line for each
denial, with the client address and the port:

```sh
kubectl -n <namespace> logs <pod> -c istio-proxy | grep rbac_access_denied
```

If the client has a sidecar and the policy names it, the client connected without
its identity. Check that the port is in `istio-mesh-direct.yaml` and that no
`DestinationRule` turns mTLS off.

**What a sidecar received from istiod:**

```sh
istioctl proxy-status
istioctl proxy-config listeners <pod> -n <namespace>
istioctl proxy-config clusters <pod> -n <namespace>
```

## Roll back

- **Step 3**: revert it. ztunnel and istio-cni come back, and the operator returns
  to ambient. The workloads keep their sidecars.
- **Step 2**: revert it while step 3 is not merged. The pods restart into ambient.
  If step 3 is merged, revert step 3 first and wait until ztunnel is ready on all
  nodes.
- **Step 1**: revert it only after step 2 is reverted and no pod has a sidecar.
