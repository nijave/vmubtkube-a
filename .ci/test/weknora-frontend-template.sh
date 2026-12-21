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

echo "ok: frontend template matches vendored upstream apart from TLS changes"
