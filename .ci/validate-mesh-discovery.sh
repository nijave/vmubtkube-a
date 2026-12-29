#!/bin/sh
set -euo pipefail

# istiod ignores the namespaces that discoverySelectors in
# application.istiod.yaml excludes. Fails when
#   - the selector could also hide a namespace that nobody listed,
#   - istio-require-sidecar does not reject mesh pods in the same namespaces, or
#   - an ignored namespace has mesh workloads or Istio resources, or an Istio
#     resource names a host there.
#
# Input: PROM_OBJECTS, every object that Argo CD applies, from
# .ci/validate-prom-selectors.sh with PROM_OBJECTS_OUT.

OBJECTS=${PROM_OBJECTS:?set PROM_OBJECTS to the output of validate-prom-selectors.sh}

PROBLEMS=$(jq -r -f "$(dirname "$0")/mesh-discovery.jq" "$OBJECTS" | sort -u)
if [ -n "$PROBLEMS" ]; then
  echo "$PROBLEMS"
  echo "ERROR: see docs/istio-sidecar-runbook.md, \"Namespaces that istiod ignores\"" >&2
  exit 1
fi
echo "No mesh workload or Istio resource depends on a namespace that istiod ignores."
