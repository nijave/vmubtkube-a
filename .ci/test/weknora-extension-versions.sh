#!/bin/sh
# Fail when the WeKnora CNPG Cluster's versions disagree:
# - A Database-managed extension version differs from the version in its
#   image-volume tag. Renovate bumps only the image reference; this keeps the
#   PR red until the Database version follows, so CNPG runs
#   ALTER EXTENSION ... UPDATE against the new library.
# - An extension image is built for a different PostgreSQL major than
#   imageName (the -NN- in its tag). Renovate treats that part of the tag as a
#   compatibility suffix and never changes it, so a PG-major bump of imageName
#   alone mounts old-major libraries and pg_upgrade cannot start the new
#   server (pg_search is in shared_preload_libraries).
# - The barman plugin serverName does not end in pg<major>. A PG-major
#   upgrade restarts the timeline at 1, so its WAL would overwrite the old
#   major's archive.
# Run: sh .ci/test/weknora-extension-versions.sh [cluster-file]
set -eu
cd "$(dirname "$0")/../.."
f=${1:-weknora/cluster.weknora.yaml}
rc=0

image=$(yq ea 'select(.kind == "Cluster") | .spec.imageName' "$f")
major=$(printf '%s\n' "$image" | sed -nE 's/^.*:([0-9]+)(\.[0-9]+)*(-.*)?$/\1/p')
if [ -z "$major" ]; then
  echo "FAIL: cannot read the PostgreSQL major from imageName '$image'" >&2
  exit 1
fi
echo "ok: imageName PostgreSQL major $major"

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

  ext_major=$(printf '%s\n' "$ref" | sed -nE 's/^.*-([0-9]+)-[a-z]+$/\1/p')
  if [ "$ext_major" != "$major" ]; then
    echo "FAIL: $ext image reference '$ref' is for PostgreSQL '$ext_major' but imageName is $major" >&2
    rc=1
  else
    echo "ok: $ext image built for PostgreSQL $major"
  fi
done

server=$(yq ea 'select(.kind == "Cluster") | .spec.plugins[] | select(.name == "barman-cloud.cloudnative-pg.io") | .parameters.serverName' "$f")
case "$server" in
  *-pg"$major")
    echo "ok: barman serverName $server" ;;
  *)
    echo "FAIL: barman serverName '$server' does not end in -pg$major" >&2
    rc=1 ;;
esac

exit "$rc"
