#!/bin/sh
set -euo pipefail

# Fails when an AuthorizationPolicy allows a principal, but the Istio Sidecar
# of that caller (istio-sidecar-scope.yaml) has no host that reaches the port.
# The caller then connects without its identity and the policy denies it.
#
# It also fails when a Sidecar names a Service that does not exist.
#
# Not covered, because no manifest says it: a caller that a policy allows
# without a principal, a Service whose targetPort is a name (it counts as a
# match), and whether the client uses the Service or the pod IP. The last one
# needs a headless Service (docs/istio-sidecar-runbook.md).
#
# Input: PROM_OBJECTS, every object that Argo CD applies, from
# .ci/validate-prom-selectors.sh with PROM_OBJECTS_OUT.

OBJECTS=${PROM_OBJECTS:?set PROM_OBJECTS to the output of validate-prom-selectors.sh}

PROBLEMS=$(jq -r -f "$(dirname "$0")/sidecar-scope.jq" "$OBJECTS" | sort -u)
if [ -n "$PROBLEMS" ]; then
  echo "$PROBLEMS"
  echo "ERROR: fix istio-sidecar-scope.yaml, see docs/istio-sidecar-runbook.md" >&2
  exit 1
fi
echo "Every principal in an AuthorizationPolicy is in the scope of its caller."
