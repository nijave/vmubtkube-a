#!/bin/sh
# Fail when a Database-managed extension version differs from the version in
# its image-volume tag. Renovate bumps only the image reference; this keeps
# the PR red until the Database version follows, so CNPG runs
# ALTER EXTENSION ... UPDATE against the new library.
# Run: sh .ci/test/weknora-extension-versions.sh
set -eu
cd "$(dirname "$0")/../.."
f=weknora/cluster.weknora.yaml
rc=0
for ext in pg_search vector; do
  ref=$(yq ea "select(.kind == \"Cluster\") | .spec.postgresql.extensions[] | select(.name == \"$ext\") | .image.reference" "$f")
  want=$(printf '%s\n' "$ref" | sed -nE 's/^.*:([0-9]+\.[0-9]+\.[0-9]+)-.*$/\1/p')
  have=$(yq ea "select(.kind == \"Database\") | .spec.extensions[] | select(.name == \"$ext\") | .version" "$f")
  if [ -z "$want" ] || [ "$want" != "$have" ]; then
    echo "FAIL: $ext image reference '$ref' but Database version '$have'" >&2
    rc=1
  else
    echo "ok: $ext $have"
  fi
done
exit "$rc"
