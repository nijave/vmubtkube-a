#!/bin/sh
# Fail when the Immich CNPG Cluster's PostgreSQL major, vchord extension image,
# preload library, Database entry, or barman serverName disagree.
# Run: sh .ci/test/immich-extension-versions.sh [cluster-file]
set -eu
cd "$(dirname "$0")/../.."
f=${1:-immich/cluster.immich.yaml}
rc=0

image=$(yq ea 'select(.kind == "Cluster") | .spec.imageName' "$f")
major=$(printf '%s\n' "$image" | sed -nE 's/^.*:([0-9]+)(\.[0-9]+)*(-[a-z0-9-]+)?$/\1/p')
if [ -z "$major" ]; then
  echo "FAIL: cannot read the PostgreSQL major from imageName '$image'" >&2
  exit 1
fi
echo "ok: imageName PostgreSQL major $major"

ref=$(yq ea 'select(.kind == "Cluster") | .spec.postgresql.extensions[] | select(.name == "vchord") | .image.reference' "$f")
ext_version=$(printf '%s\n' "$ref" | sed -nE 's/^.*:([0-9]+\.[0-9]+\.[0-9]+)-([0-9]+)$/\1/p')
ext_major=$(printf '%s\n' "$ref" | sed -nE 's/^.*:([0-9]+\.[0-9]+\.[0-9]+)-([0-9]+)$/\2/p')
if [ -z "$ext_version" ] || [ -z "$ext_major" ]; then
  echo "FAIL: cannot read vchord extension image reference '$ref'" >&2
  rc=1
elif [ "$ext_major" != "$major" ]; then
  echo "FAIL: vchord image '$ref' is for PostgreSQL '$ext_major' but imageName is $major" >&2
  rc=1
else
  echo "ok: vchord $ext_version for PostgreSQL $major"
fi

preload=$(yq ea 'select(.kind == "Cluster") | .spec.postgresql.shared_preload_libraries[]' "$f" | tr '\n' ' ')
case " $preload " in
  *" vchord "*|*" vchord.so "*)
    echo "ok: vchord is in shared_preload_libraries" ;;
  *)
    echo "FAIL: shared_preload_libraries does not include vchord" >&2
    rc=1 ;;
esac

db_ext=$(yq ea 'select(.kind == "Database") | .spec.extensions[] | select(.name == "vchord") | .name' "$f")
db_ensure=$(yq ea 'select(.kind == "Database") | .spec.extensions[] | select(.name == "vchord") | .ensure' "$f")
if [ "$db_ext" != "vchord" ] || [ "$db_ensure" != "present" ]; then
  echo "FAIL: Database does not declare the vchord extension with ensure: present" >&2
  rc=1
else
  echo "ok: Database vchord extension declared"
fi

server=$(yq ea 'select(.kind == "Cluster") | .spec.plugins[] | select(.name == "barman-cloud.cloudnative-pg.io") | .parameters.serverName' "$f")
case "$server" in
  *-pg"$major")
    echo "ok: barman serverName $server" ;;
  *)
    echo "FAIL: barman serverName '$server' does not end in -pg$major" >&2
    rc=1 ;;
esac

exit "$rc"
