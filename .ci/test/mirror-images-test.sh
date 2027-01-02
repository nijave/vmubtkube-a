#!/bin/sh
set -eu

# Hermetic tests for .ci/mirror-images.sh: no network, no registry. regctl is
# stubbed and records each copy.
# Run: sh .ci/test/mirror-images-test.sh

cd "$(dirname "$0")/../.."
# See .ci/test/verify-images-test.sh: pre-commit exports these.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
SCRIPT="$PWD/.ci/mirror-images.sh"
MIRROR=registry.apps.nickv.me

mkdir -p "$TMP/bin" "$TMP/repo/woodpecker"
cat > "$TMP/bin/regctl" <<STUB
#!/bin/sh
[ "\$1 \$2" = "image copy" ] && printf '%s -> %s\n' "\$3" "\$4" >> "$TMP/calls"
exit 0
STUB
chmod +x "$TMP/bin/regctl"
: > "$TMP/calls"

cd "$TMP/repo"
git init -q
git config user.email ci@test
git config user.name ci
cat > renovate.json <<EOF
{"kubernetes": {"registryAliases": {"$MIRROR": "index.docker.io"}}}
EOF
cat > woodpecker/buildkit.woodpecker.yaml <<EOF
kind: ConfigMap
metadata: {name: buildkitd-config}
data: {$MIRROR.crt: test}
EOF
git add renovate.json woodpecker/buildkit.woodpecker.yaml
git commit -q -m init

D=sha256:0000000000000000000000000000000000000000000000000000000000000000
cat > app.yaml <<EOF
line:
  # renovate: datasource=docker registryUrl=https://quay.io depName=org/line
  image: $MIRROR/org/line:v1@$D
fullPath:
  image:
    registry: $MIRROR/library/busybox
    tag: 1.38.0
split:
  image:
    registry: $MIRROR
    # renovate: datasource=docker registryUrl=https://quay.io depName=org/split
    repository: org/split
    tag: v2@$D
otherRegistry:
  image:
    registry: quay.io
    repository: org/other
    tag: v3
EOF
git add app.yaml
git commit -q -m change

BASE_REF=HEAD~1 PATH="$TMP/bin:$PATH" sh "$SCRIPT" > "$TMP/out" 2>&1 || {
  cat "$TMP/out" >&2
  exit 1
}
cat > "$TMP/want" <<EOF
index.docker.io/library/busybox:1.38.0 -> $MIRROR/library/busybox:1.38.0
quay.io/org/line:v1 -> $MIRROR/org/line:v1
quay.io/org/split:v2 -> $MIRROR/org/split:v2
EOF
sort "$TMP/calls" | diff "$TMP/want" - || { cat "$TMP/out" >&2; exit 1; }
echo "ok: line, full-path and split image references"
