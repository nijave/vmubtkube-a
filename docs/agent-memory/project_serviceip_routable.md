---
name: ServiceIPs are routable outside the cluster
description: ClusterIPs are routable off-cluster; external or mixed traffic uses external-dns hostnames in k8s (local) or apps (internet) with TLS and auth
type: project
originSessionId: 270a1ef9-b123-461b-ac04-d744a7ea0d41
---
In this cluster, the Kubernetes Service network is routable from outside the cluster. External-dns publishes DNS records pointing at ServiceIPs. Externally reachable or mixed internal/external Services must use an external-dns managed hostname:

- `*.k8s.somemissing.info` for "local" access (LAN, client-access VPN, site-to-site VPN), typically a plain ClusterIP Service with `external-dns.kubernetes.io/hostname: <fqdn>`.
- `*.apps.somemissing.info` for "internet" access via the Contour edge (HTTPProxy), defaulting to the mTLS pattern unless explicitly requested to be public or not require mTLS. Because `apps.somemissing.info` uses split-horizon DNS and the router also performs NAT hairpin, public hostnames also need a matching CNAME in `~/Documents/workspace/code/configuration/dnsimple` to resolve from the internet.

Every hostname in either zone must use Let's Encrypt cert-manager server TLS and have authentication enabled when supported by the software unless explicitly requested to be public. See "DNS zones and TLS" in `README.md` and "Policy selection guidance" in `docs/istio-ambient-runbook.md`.

**Why:** The cluster's Service CIDR is routable on the surrounding network, so LoadBalancer/NodePort isn't needed for L4 exposure. Many existing services (e.g. `sonarr.yaml`, `prowlarr.yaml`, `application.otel-collector.yaml`) use ClusterIP + external-dns.

**How to apply:** For cluster-external or mixed internal/external traffic, publish an external-dns managed hostname in the zone matching the audience. Do not expose such traffic via ad-hoc ClusterIPs, pod IPs, or unmanaged hostnames. Use Contour HTTPProxy when L7 features are needed; internet-facing services follow the mTLS pattern by default. For cluster-internal service-to-service policy, prefer Istio `AuthorizationPolicy` over Calico `NetworkPolicy`, keeping Calico only for legacy/unmeshed gaps (see `docs/istio-ambient-runbook.md`).

**Caveat (2026-08-20 incident, resolved 2026-08-21):** external-dns v0.22
switched its default annotation prefix to the GA `external-dns.kubernetes.io/`;
these services still used the alpha prefix, so the service source produced an
empty desired set and sync deleted every service-sourced record it owned
(~35 records; PRs #459/#460 recovered). All services now carry the GA
`external-dns.kubernetes.io/hostname` key, and the deployment pins
`--annotation-prefix=external-dns.kubernetes.io/` explicitly (migration: #461
staged the GA keys, #464 flipped the flag, this PR removed the alpha keys).
Annotate new Services with the GA key, and keep the flag explicit so a future
default change cannot silently empty the desired set again.
