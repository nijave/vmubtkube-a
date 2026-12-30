#!/bin/sh
# Self-test for .ci/test/immich-extension-versions.sh: the real manifest must
# pass, and mutated copies must fail for each guard failure mode.
# Run: sh .ci/test/immich-extension-versions-test.sh
set -eu
cd "$(dirname "$0")/../.."

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

guard=.ci/test/immich-extension-versions.sh
manifest=immich/cluster.immich.yaml

if ! actual=$(sh "$guard" "$manifest" 2>&1); then
  printf '%s\n' "$actual" >&2
  echo "FAIL: guard rejected the real manifest" >&2
  exit 1
fi
printf '%s\n' "$actual"
echo "ok: real manifest passes"

expect_fail() {
  name=$1
  phrase=$2
  file=$3
  if out=$(sh "$guard" "$file" 2>&1); then
    printf '%s\n' "$out" >&2
    echo "FAIL: $name fixture unexpectedly passed" >&2
    exit 1
  fi
  if ! printf '%s\n' "$out" | grep -qE "$phrase"; then
    printf '%s\n' "$out" >&2
    echo "FAIL: $name fixture did not report '$phrase'" >&2
    exit 1
  fi
  echo "ok: $name fixture rejected"
}

sed 's|postgresql:19.0-standard-bookworm|postgresql:18.6-standard-bookworm|' \
  "$manifest" > "$tmp/operand-major.yaml"
expect_fail "operand major mismatch" \
  "FAIL: vchord image .* is for PostgreSQL '19' but imageName is 18" \
  "$tmp/operand-major.yaml"

sed 's|pgsty/cnpg/vchord:1.5.0-19|pgsty/cnpg/vchord:1.5.0-18|' \
  "$manifest" > "$tmp/vchord-major.yaml"
expect_fail "vchord image major mismatch" \
  "FAIL: vchord image .* is for PostgreSQL '18' but imageName is 19" \
  "$tmp/vchord-major.yaml"

sed 's|"vchord.so"|"other.so"|' \
  "$manifest" > "$tmp/preload.yaml"
expect_fail "missing preload library" \
  "FAIL: shared_preload_libraries does not include vchord" \
  "$tmp/preload.yaml"

sed 's|serverName: immich-pg19|serverName: immich-pg18|' \
  "$manifest" > "$tmp/server-name.yaml"
expect_fail "barman serverName mismatch" \
  "FAIL: barman serverName 'immich-pg18' does not end in -pg19" \
  "$tmp/server-name.yaml"

echo "all immich extension version guard tests passed"
