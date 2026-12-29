# See validate-mesh-discovery.sh. Prints one line for each problem.
"kubernetes.io/metadata.name" as $key
| def names($expr): [$expr | scan("'([^']+)'")[0]] | sort;
[.[] | select(.kind == "Application" and .metadata.name == "istiod")
  | .spec.source.helm.valuesObject.meshConfig.discoverySelectors][0] as $selectors
| [.[] | select(.kind == "ValidatingAdmissionPolicy" and .metadata.name == "istio-require-sidecar")
  | .spec.variables[] | select(.name == "undiscoveredNamespaces") | .expression][0] as $expr
| ($selectors[0].matchExpressions[0].values // [] | sort) as $ignored
| if $selectors != [{matchExpressions: [{key: $key, operator: "NotIn", values: $selectors[0].matchExpressions[0].values?}]}]
  then "discoverySelectors must be exactly one NotIn on \($key): any other form can hide a new namespace"
  else empty end,
  if names($expr // "") != $ignored
  then "undiscoveredNamespaces in istio-require-sidecar \(names($expr // "")) and discoverySelectors \($ignored) differ"
  else empty end,
  if $ignored | index("istio-system")
  then "istio-system holds the mesh-wide policies and must stay discovered"
  else empty end,
  ( .[]
    | ((.apiVersion // "") | test("^[a-z]+\\.istio\\.io/")) as $istio
    | (if .kind == "Namespace" then .metadata.name else .metadata.namespace end) as $ns
    | "\(.kind) \($ns)/\(.metadata.name)" as $id
    | if any($ignored[]; . == $ns) then
        if $istio then "\($id): istiod ignores Istio resources in this namespace"
        # An Application has the labels in its Helm values, for another namespace.
        elif .kind != "Application" and (
          (.kind == "Namespace" and .metadata.labels["istio-injection"] == "enabled")
          or ([.. | objects | .["sidecar.istio.io/inject"]? | select(. == "true")] | length > 0))
        then "\($id): mesh workload in a namespace that istiod ignores"
        else empty end
      elif $istio then
        ([.spec | .. | strings] as $s
          | $ignored[] as $i
          | select(any($s[]; test("(^|\\.)\($i)\\.svc(\\.|$)") or startswith($i + "/")))
          | "\($id) names a host in \($i), which istiod ignores")
      else empty end )
