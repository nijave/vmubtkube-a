#!/bin/sh
# Fail when the WeKnora frontend nginx ConfigMap drifts from the vendored
# upstream nginx.conf, allowing only the active listener/server_name and the
# added TLS directives.
# Run: sh .ci/test/weknora-frontend-template.sh
set -euo pipefail
cd "$(dirname "$0")/../.."

manifest=weknora/frontend.yaml
upstream=vendored/weknora/frontend/nginx.conf
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

yq -e 'select(.kind == "ConfigMap" and .metadata.name == "weknora-frontend-nginx") | .data["default.conf.template"]' "$manifest" > "$tmp/raw"
# yq appends its own newline after the block scalar's trailing newline.
sed -e '${/^$/d;}' "$tmp/raw" > "$tmp/rendered"
[ -s "$tmp/rendered" ] || fail "default.conf.template not found in $manifest"

# The TLS-specific additions must actually be present; normalizing them away
# alone would let a template that never added them compare equal to upstream.
grep -qxE '[[:space:]]*listen 8443 ssl;' "$tmp/rendered" \
  || fail "template is missing 'listen 8443 ssl;'"
grep -qxE '[[:space:]]*server_name weknora\.k8s\.somemissing\.info;' "$tmp/rendered" \
  || fail "template is missing the WeKnora server_name"
grep -qxE '[[:space:]]*http2 on;' "$tmp/rendered" \
  || fail "template is missing 'http2 on;'"
grep -qxE '[[:space:]]*ssl_certificate /etc/nginx/tls/tls\.crt;' "$tmp/rendered" \
  || fail "template is missing ssl_certificate"
grep -qxE '[[:space:]]*ssl_certificate_key /etc/nginx/tls/tls\.key;' "$tmp/rendered" \
  || fail "template is missing ssl_certificate_key"
grep -qxE '[[:space:]]*ssl_protocols TLSv1\.2 TLSv1\.3;' "$tmp/rendered" \
  || fail "template is missing ssl_protocols"

sed -E \
  -e 's/^([[:space:]]*)listen 8443 ssl;$/\1listen 80;/' \
  -e 's/^([[:space:]]*)server_name weknora\.k8s\.somemissing\.info;$/\1server_name localhost;/' \
  -e '/^[[:space:]]*http2 on;$/d' \
  -e '/^[[:space:]]*ssl_certificate \/etc\/nginx\/tls\/tls\.crt;$/d' \
  -e '/^[[:space:]]*ssl_certificate_key \/etc\/nginx\/tls\/tls\.key;$/d' \
  -e '/^[[:space:]]*ssl_protocols TLSv1\.2 TLSv1\.3;$/d' \
  "$tmp/rendered" > "$tmp/normalized"

if ! diff -u "$upstream" "$tmp/normalized"; then
  fail "frontend config template differs from vendored upstream beyond TLS changes"
fi

# The frontend -> app hop must go through the tcp-* Service app-mesh (see
# weknora/frontend.yaml): an `http`-named port makes the sidecar route by the
# public Host header to PassthroughCluster (plaintext -> app sidecar 403),
# while a tcp-* port keeps the hop L4 mTLS and preserves the Host header.
yq -e 'select(.kind == "Service" and .metadata.name == "app-mesh" and .metadata.namespace == "weknora")' "$manifest" >/dev/null \
  || fail "manifest is missing Service app-mesh in namespace weknora"
yq -e 'select(.kind == "Service" and .metadata.name == "app-mesh")
  | .spec.ports[] | select(.name == "tcp-app" and .port == 8080 and .targetPort == 8080)' "$manifest" >/dev/null \
  || fail "Service app-mesh must expose one tcp-app port 8080 -> targetPort 8080 (TCP)"
yq -e 'select(.kind == "Service" and .metadata.name == "app-mesh"
  and .spec.ports[0].protocol == "TCP"
  and .spec.selector["app.kubernetes.io/name"] == "weknora"
  and .spec.selector["app.kubernetes.io/instance"] == "weknora"
  and .spec.selector["app.kubernetes.io/component"] == "app")' "$manifest" >/dev/null \
  || fail "Service app-mesh must be TCP with selector name=weknora, instance=weknora, component=app"
yq -e 'select(.kind == "Service" and .metadata.name == "app-mesh" and .spec.clusterIP != "None")' "$manifest" >/dev/null \
  || fail "Service app-mesh must not be headless (nginx resolves its stable ClusterIP at startup)"
yq -e 'select(.kind == "Service" and .metadata.name == "app-mesh" and .metadata.annotations["networking.istio.io/exportTo"] == ".")' "$manifest" >/dev/null \
  || fail "Service app-mesh must be exported to the weknora namespace only (networking.istio.io/exportTo: \".\")"
yq -e 'select(.kind == "Deployment" and .metadata.name == "weknora-frontend")
  | .spec.template.spec.containers[] | select(.name == "frontend")
  | .env[] | select(.name == "APP_HOST" and .value == "app-mesh")' "$manifest" >/dev/null \
  || fail "Deployment weknora-frontend frontend container must set APP_HOST=app-mesh"

echo "ok: frontend template matches vendored upstream apart from TLS changes"
echo "ok: frontend -> app hop uses Service app-mesh (tcp-app, L4 mTLS, Host preserved)"
