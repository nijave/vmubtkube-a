# Istio sidecar runbook

Every mesh pod has its own Envoy (`istio-proxy`). It gives the pod a mesh
identity from its ServiceAccount and enforces the `AuthorizationPolicies` for
all captured inbound traffic, including traffic from pods on the same node.

Ambient mode did not check same-node traffic, and its capture could fail open.
[`istio-ambient-runbook.md`](istio-ambient-runbook.md) is its history.

**Rule: a pod that should be in the mesh never runs outside it.** If injection
fails, the pod is blocked. Do not work around a blocked pod. Repair the
injection.

## Leftovers of ambient on the nodes

Three pull requests moved the workloads from ambient to sidecars and then removed
ztunnel and istio-cni. The nodes can still have parts of istio-cni:

- `/etc/cni/net.d/02-istio-cni.conflist`, if the node was down when istio-cni was
  removed. No pod can start on the pod network of such a node.
- Cached CNI configuration of sandboxes from the ambient time. It names the
  `istio-cni` plugin, and CRI-O needs the plugin to delete such a sandbox.

`istio-cni-cleanup.yaml` handles both, also on a node that comes back later.
Delete that file after every node had one reboot.

**New nodes**: the node setup script (`k8s-setup-user-data.sh` in the infra
directory, not in this repository) must not register nodes with the taint
`cni.istio.io/not-ready`. The istiod controller that removed it is gone, so pods
cannot schedule onto such a node. The alert `IstioNodeStillTainted` reports it.

## Add a workload

1. Give it its own ServiceAccount.
2. Add an `AuthorizationPolicy` with source `principals` and destination `ports`.
   The mesh-wide default deny (`istio-system/allow-nothing`) closes a workload
   without one. A workload with no inbound port needs none.
3. In a namespace with `istio-injection: enabled`, the pod gets a sidecar. In a
   mixed namespace (one without that label, such as `default` or `media`), add
   the pod label
   `sidecar.istio.io/inject: "true"`, and add the ServiceAccount to
   `meshServiceAccounts` in `istio-sidecar-admission.yaml`. Admission then rejects
   the pod if a chart change drops the label.
4. Name each Service port for its protocol: `http-`, `grpc-`, `tcp-`, or
   `https-`/`tls-` if the application has its own TLS. A port named `http` that
   carries TLS does not work.
5. If a client connects to the **pod IP** (Contour, Prometheus, the CloudNativePG
   operator, Thanos, NATS), make the Service headless
   ([Callers that use the pod IP](#callers-that-use-the-pod-ip)). Without it, the
   client's sidecar passes the connection on without a mesh identity, and a
   policy with principals rejects it.
6. If a policy names a client in another namespace, add the Service to the scope
   of that client in `istio-sidecar-scope.yaml` ([Sidecar scope](#sidecar-scope)).
   Do this in both directions if the new workload is also a client. CI fails if an
   entry is missing.
7. If a proxy in the pod forwards the `Host` header of its clients, read
   [Wrong Host header](#wrong-host-header).

### Callers that use the pod IP

A sidecar gives an identity only to connections to Services that it knows. For a
headless Service with a TCP port, istiod gives it a listener for each pod IP, so
a connection to a pod IP belongs to that Service too. Contour always connects to
pod IPs, so a web application behind an `HTTPProxy` needs such a Service:

- `clusterIP: None`, and the name `<application>-headless`. `clusterIP` is
  immutable, so an existing Service needs a new name.
- `port` is the container port. The sidecar matches the pod IP and this port.
- The port is TCP for Istio, also if the application speaks HTTP: a name that
  starts with `tcp-`, or `appProtocol: tcp` if a chart sets the name. A headless
  Service with an HTTP port gets no listener for each pod IP. The cost is that
  the sidecars report TCP metrics only for this port.
- In a mixed namespace, add a `DestinationRule` with `ISTIO_MUTUAL` for the
  Service, as in `paseo.yaml`. The other namespaces have one with a wildcard.
- Add the Service to the scope of Contour's Envoy, and of Prometheus if it
  scrapes the port, in `istio-sidecar-scope.yaml`.

Use this Service for all callers, and do not add a second one for the same pods.
Istio does not support a pod in several Services that [use one port number for
different protocols](https://istio.io/latest/docs/ops/deployment/application-requirements/).
Also, if a headless Service and another Service select the same pod, istiod
1.32.2 does not tell connected callers about a new ServiceAccount of the pod.
They reject its certificate until they connect to istiod again, which takes up to
30 minutes. Tests with two Services showed this with equal and with different
protocols and ports, and tests with one Service did not.

`mesh-direct` in `istio-mesh-direct.yaml` is the older solution: one more
headless Service for all mesh pods of a namespace. It stays where the
application's own Service cannot be headless:

- An operator makes the Service (CloudNativePG, Prometheus, Alertmanager).
- The chart has no setting for it (Papra).
- The Service needs a ClusterIP or HTTP balancing.

There, add the port to `mesh-direct`, and the ServiceAccount to
`subjectAltNames` if its DestinationRule has that list.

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

## Sidecar scope

A sidecar knows the Services of its own namespace and the few others in
`istio-sidecar-scope.yaml`. That file has the rules for an entry. Traffic to all
other destinations works, but the sidecar passes it on unchanged to the address
that the client used (`PassthroughCluster`). What it loses:

- **The mesh identity.** A policy with principals denies the connection. A
  missing entry never opens access, except where a rule has
  `notPrincipals: ["*"]` (the web UIs in `media`): the caller then counts as a
  client without an identity and gets in.
- **mTLS.** Services in other namespaces that let everybody in (RustFS, NATS,
  the OTLP receivers, `weknora-frontend`) have their own TLS. A new one with
  plain HTTP needs an entry to stay encrypted, as `thanos-query` has.
- **HTTP retries, and balancing for each request.** The client's connection goes
  to one pod that kube-proxy selects. Today this affects only the OTLP exports to
  HyperDX, which has one collector pod.
- **Metrics for each destination.** The client's sidecar reports
  `destination_service_name="PassthroughCluster"`. The sidecar of the
  destination still reports the traffic, but without the client's identity.
- **`DestinationRules` of the destination.** They have no effect on this client.

Two effects on a change of the scope:

- Running sidecars use the new scope in seconds, without a restart. Open
  connections to a Service that leaves the scope close once, after about 45
  seconds. New connections do not fail.
- The memory goes down only when the pod restarts. Envoy frees the
  configuration, but the process keeps the pages.

A server that speaks first (MySQL, SMTP, SSH) hangs on a port that a Service in
the scope declares as HTTP, because the sidecar waits for the client's request.
Without the scope, this was true for the HTTP ports of the whole cluster.

## What blocks a pod

| Failure | Result |
|---|---|
| istiod or the injector webhook does not answer | The API server rejects the pod (`failurePolicy: Fail`) |
| The webhook does not see the pod, or was deleted | `istio-require-sidecar` rejects the pod |
| `hostNetwork`, `sidecar.istio.io/inject: "false"`, or an annotation that excludes traffic | `istio-require-sidecar` rejects the pod |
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

### Argo CD cannot start

Argo CD is in the mesh, and it also deploys istiod. If istiod or the injector is
broken and the Argo CD pods restart, Argo CD cannot repair the mesh. Running pods
are not affected. To run Argo CD without sidecars for the time of the repair:

```sh
# 1. Argo CD must not undo the next steps. The root app first.
for app in vmubtkube-a argocd; do
  kubectl -n argocd patch application "$app" --type merge \
    -p '{"spec":{"syncPolicy":{"automated":null}}}'
done
# 2. Let the API server accept pods without a sidecar (whole cluster).
kubectl delete validatingadmissionpolicybinding istio-require-sidecar
# 3. Remove the sidecars from Argo CD. The injector webhook then ignores the pods.
for w in deploy/argocd-redis deploy/argocd-repo-server deploy/argocd-server \
    deploy/argocd-notifications-controller sts/argocd-application-controller; do
  kubectl -n argocd patch "$w" --type merge -p \
    '{"spec":{"template":{"metadata":{"labels":{"sidecar.istio.io/inject":null}}}}}'
done
# A StatefulSet does not replace a pod that never became ready.
kubectl -n argocd delete pod argocd-application-controller-0 --ignore-not-found
```

The policies in `argocd` need no change, because nothing enforces them in a pod
without a sidecar. Repair istiod in git and sync the `istiod` application. When
istiod is ready, turn the root app on again. It restores the `argocd`
application, the binding and the sidecars:

```sh
kubectl -n argocd patch application vmubtkube-a --type merge \
  -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'
```

## What the sidecar does not cover

- **Inbound ports that are excluded**: Contour's Envoy 8080 and 8443,
  `weknora-frontend` 8443, and TCP 5140 (syslog) of the central collector. These
  ports are open to clients without a mesh identity. The clients' real addresses
  would be lost in the sidecar. `istio-require-sidecar` allows only these.
- **rtorrent, except its metrics.** gluetun owns the network of that pod, so the
  sidecar takes only inbound 9135 and no outbound traffic. RPC (5000) and Flood
  (3000) have only their own logins and no mesh encryption. See
  [Pods behind a VPN container](#pods-behind-a-vpn-container).
- **UDP**: syslog, and gossip between the Alertmanagers.
- **The sidecar's own ports**: 15020 (metrics and probes), 15021 (health) and
  15090 (Envoy's own metrics, which Prometheus cannot scrape, see
  [Sidecar metrics](#sidecar-metrics)).
- **Privileged containers, capabilities such as `NET_ADMIN`, and `hostPath`
  mounts.** They can change or avoid the iptables rules, and admission does not
  check them. `istio-require-sidecar` finds mistakes, not hostile pods.
- **A root process that changes its user to 1337.** The sidecar takes its traffic
  for its own and lets it out without a mesh identity, so a policy with
  principals rejects it. Admission sees only the user in the pod spec.
- **A new workload in a mixed namespace without the label and without an entry in
  `meshServiceAccounts`.** Nothing knows that it should be in the mesh.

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

## Pods behind a VPN container

`rtorrent.yaml` is the example. gluetun starts after the sidecar, sets its own
routes and drops all traffic that is not allowed. The sidecar must not capture the
traffic of the tunnel. The pod needs all of these parts:

| Part | Without it |
|---|---|
| `includeInboundPorts` with the ports for the mesh, `includeOutboundIPRanges: ""` | The sidecar captures the traffic of the tunnel. Admission rejects the pod |
| The same ports in `inboundOnlyPorts` in `istio-sidecar-admission.yaml` | Admission rejects the pod |
| `hostAliases` entry for `istiod.istio-system.svc` with its ClusterIP | The sidecar does not find istiod, and the pod stays in `Init` |
| gluetun `FIREWALL_INPUT_PORTS` with 15006, 15020 and 15021, and without the ports for the mesh | 15006: no connection reaches the sidecar. 15020: the probes fail. With a mesh port in the list, a connection that the sidecar did not capture gets in |
| gluetun `FIREWALL_OUTBOUND_SUBNETS` with the Service range | The sidecar loses istiod when the tunnel starts |
| `DestinationRule` with `tls.mode: DISABLE` for each Service of a port that is not captured | Clients in the mesh send mTLS to an application that does not know it |
| `Sidecar` with egress `~/*`, `ProxyConfig` with `CLOUD_PLATFORM: none` | DNS queries of the sidecar for internal names leave through the VPN, or at the start outside it |

If the istiod Service is created again, its ClusterIP changes. Then change the
`hostAliases` entry: a running pod loses istiod, and a new one does not start.

## Sidecar metrics

Prometheus must scrape the sidecars on port 15020, not on 15090. Each Envoy
listens on `0.0.0.0:15090`, also the one in the Prometheus pod. That Envoy gets
all outbound connections of Prometheus, and it answers a connection to port 15090
of any pod itself. Every target is then up and returns the stats of Prometheus
under the labels of another pod. Nothing listens on 15020 in Envoy, so the
connection goes to the pod. A NetworkPolicy for a mesh pod must allow 15020.
Do not turn on the secure metrics ports of Envoy (`ENVOY_SECURE_*`, 15091 and
15092) for the whole mesh: they have the same fault. Do not turn on
`METRICS_LOCALHOST_ACCESS_ONLY` either: it closes 15020 to Prometheus.

`IstioSidecarMetricsFromPrometheus` reports this fault. "Target up" does not show
that a target is correct. Compare the values in Prometheus with the pod's own:

```sh
kubectl -n <namespace> exec <pod> -c istio-proxy -- \
  pilot-agent request GET stats/prometheus | grep '^istio_tcp_connections_opened_total'
# In Prometheus:
#   istio_tcp_connections_opened_total{job="istio-sidecar",namespace="<namespace>",pod="<pod>"}
# Expected: the same series, with values not older than one scrape (60s).
```

Prometheus scraped 15090 from 2026-12-29 17:34 UTC until this section was added.
Do not use the sidecar metrics of that time, in Prometheus or in Thanos. Their
`instance` label ends in `:15090`. Correct data has `:15020`.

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
its identity. A TCP log line shows it near the end: an identity comes with the SNI
`outbound_.<port>_._.<service>`, and without one there is the application's own
SNI or `-`. Look for the cause in this order:

1. The destination is not in the client's scope. Then this prints only a header:

   ```sh
   istioctl proxy-config clusters <client-pod> -n <namespace> --fqdn <service>.<namespace>.svc.cluster.local
   ```

   Add it to `istio-sidecar-scope.yaml`. The change works without a restart. If
   the CNPG operator is the client, the status of the `Cluster` is `Instance
   Status Extraction Error: HTTP communication issue`.
2. The client uses the pod IP, and no headless Service in its scope has the port
   ([Callers that use the pod IP](#callers-that-use-the-pod-ip)).
3. The client sends a wrong `Host` header ([below](#wrong-host-header)).
4. A `DestinationRule` turns mTLS off.

The alert does not see a client that connects less often than about every 7
minutes, such as a login or a CronJob. Read the log after a change.

**What a sidecar received from istiod:**

```sh
istioctl proxy-status
istioctl proxy-config listeners <pod> -n <namespace>
istioctl proxy-config clusters <pod> -n <namespace>
```

A sidecar has only what is in its [scope](#sidecar-scope).

### Wrong Host header

On a port that is named `http` or `grpc`, the client's sidecar selects the
destination by the `Host` header and not by the address. A reverse proxy that
keeps the public `Host` matches no Service, so its request goes out without an
identity. If `Host` names another Service on the same port number, the request
goes to that Service.

The sign is a 403 with a public name in the log of the destination:

```
"POST /mcp/... HTTP/1.1" 403 - rbac_access_denied_matched_policy[none] ... "weknora.k8s.somemissing.info" ... inbound|8080||
```

To repair it, either send the Service name as `Host`, or, if the application
needs the public name, let the proxy use a second Service whose port name starts
with `tcp-` (`app-mesh` in `weknora/frontend.yaml`). The sidecar then selects by
address. The scope does not change this: the fault also occurs in one namespace.
Contour is not affected, because it connects to TCP ports of headless Services.

## Roll back to ambient

Revert the pull requests in the opposite order, one at a time. A workload must
never lose its sidecar before ztunnel and istio-cni work on every node.

1. Revert the removal of ambient. Wait until `ds/istio-cni-node` and `ds/ztunnel`
   are ready on all nodes. The workloads keep their sidecars.
2. Revert the move of the workloads. The pods restart into ambient.
3. Revert the preparation when no pod has a sidecar.
