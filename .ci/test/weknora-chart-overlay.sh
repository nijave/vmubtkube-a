#!/bin/sh
# Fail when the vendored/weknora/base symlink-tree overlay drifts from the
# vendir-synced vendored/weknora/upstream: missing/bad symlinks, or local
# template patches (app/docreader podLabels) beyond the exact expected blocks.
# Run: sh .ci/test/weknora-chart-overlay.sh
set -euo pipefail
cd "$(dirname "$0")/../.."

base=vendored/weknora/base
upstream=vendored/weknora/upstream

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

# Top-level files must be symlinks into ../upstream with the expected targets.
for f in .helmignore Chart.yaml README.md values.yaml; do
  [ -L "$base/$f" ] || fail "$base/$f is not a symlink"
  [ "$(readlink "$base/$f")" = "../upstream/$f" ] \
    || fail "$base/$f points at '$(readlink "$base/$f")', expected ../upstream/$f"
done

# Every upstream template must be present in the overlay.
for f in "$upstream"/templates/*; do
  name=${f##*/}
  [ -e "$base/templates/$name" ] || fail "overlay is missing templates/$name"
done

# Non-patched templates must be symlinks into ../upstream/templates.
for name in NOTES.txt _helpers.tpl frontend.yaml ingress.yaml neo4j.yaml \
            postgres.yaml pvc.yaml redis.yaml secrets.yaml serviceaccount.yaml; do
  [ -L "$base/templates/$name" ] || fail "templates/$name is not a symlink"
  [ "$(readlink "$base/templates/$name")" = "../../upstream/templates/$name" ] \
    || fail "templates/$name points at '$(readlink "$base/templates/$name")', expected ../../upstream/templates/$name"
done

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# The two locally patched templates must carry exactly the 3-line podLabels
# block, and nothing else may differ from upstream: normalize each by deleting
# the block and diff against upstream.
for name in app docreader; do
  cat > "$tmp/$name-expected" <<'EOF'
        {{- with .Values.APP.podLabels }}
        {{- toYaml . | nindent 8 }}
        {{- end }}
EOF
  sed -e "s/APP/$name/" "$tmp/$name-expected" > "$tmp/$name-block"
  sed -n "/{{- with .Values.$name.podLabels }}/,/{{- end }}/p" \
    "$base/templates/$name.yaml" > "$tmp/$name-actual"
  if ! diff -u "$tmp/$name-block" "$tmp/$name-actual"; then
    fail "templates/$name.yaml podLabels block is missing or altered"
  fi

  sed "/{{- with .Values.$name.podLabels }}/,/{{- end }}/d" \
    "$base/templates/$name.yaml" > "$tmp/$name.yaml"
  if ! diff -u "$upstream/templates/$name.yaml" "$tmp/$name.yaml"; then
    fail "templates/$name.yaml differs from upstream beyond the podLabels block"
  fi
done

echo "ok: WeKnora chart overlay matches vendored upstream apart from podLabels patches"
