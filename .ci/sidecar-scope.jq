# Input: the object list that .ci/validate-prom-selectors.sh writes. Output: one
# line per problem. See .ci/validate-sidecar-scope.sh.

def list: . // [];

# True if every label of the selector is on the object.
def selects($labels): . // {} | to_entries | all($labels[.key] == .value);

# "ns/name.ns.svc.cluster.local" -> {ns, name}. "." is the caller's namespace.
def parse_host($caller_ns):
  split("/") as [$ns, $dns]
  | { ns: (if $ns == "." then $caller_ns else $ns end),
      name: ($dns | if . == "*" then "*" else sub("\\.[^.]+\\.svc\\.cluster\\.local$"; "") end) };

. as $all
| (map(select(.kind == "Sidecar"))) as $sidecars
| (map(select(.kind == "Service"))
    | map({key: "\(.metadata.namespace)/\(.metadata.name)", value: .}) | from_entries) as $services

# Pod labels per service account. An operator creates the Prometheus and
# Alertmanager pods and sets the name label itself.
| [ $all[]
    | .metadata.namespace as $ns
    | if .kind == "Prometheus" or .kind == "Alertmanager" then
        { sa: "\($ns)/\(.spec.serviceAccountName)",
          labels: ((.spec.podMetadata.labels // {})
                   + {"app.kubernetes.io/name": (.kind | ascii_downcase)}) }
      else
        (.spec.jobTemplate? // .).spec.template?
        | select(type == "object" and .spec.containers?)
        | { sa: "\($ns)/\(.spec.serviceAccountName // "default")",
            labels: (.metadata.labels // {}) }
      end ] as $pods

# The one Sidecar that applies to a pod, or null (sees every Service).
| def scope($ns; $labels):
    [ ($sidecars[] | select(.metadata.namespace == $ns and .spec.workloadSelector
                            and (.spec.workloadSelector.labels | selects($labels)))),
      ($sidecars[] | select(.metadata.namespace == $ns and (.spec.workloadSelector | not))),
      ($sidecars[] | select(.metadata.namespace == "istio-system" and (.spec.workloadSelector | not)))
    ] | first;

  # Does this host give the caller an identity on that port of the destination?
  # A named targetPort is taken as a match.
  def reaches($caller_ns; $policy; $port):
    parse_host($caller_ns) as $h
    | ($policy.spec.selector.matchLabels // {}) as $want
    | ($h.ns == $policy.metadata.namespace or $h.ns == "*")
      and ($h.name == "*"
        or ($services["\($h.ns)/\($h.name)"] // empty
            | (.metadata.annotations["networking.istio.io/exportTo"] // "*" | split(",")) as $to
            | ($caller_ns == .metadata.namespace or any($to[]; . == "*" or . == $caller_ns))
              and all(.spec.selector // {} | to_entries[]; ($want[.key] // .value) == .value)
              and ($port == null
                   or any(.spec.ports[]; (.targetPort // .port) | . == $port or type == "string"))));

  ( $all[]
    | select(.kind == "AuthorizationPolicy" and .spec.action != "DENY") as $policy
    | $policy.spec.rules | list[]
    | [.to | list[].operation.ports | list[] | tonumber] as $ports
    | .from | list[].source.principals | list[]
    | capture("/ns/(?<ns>[^/]+)/sa/(?<sa>.+)$") as $caller
    | (if $ports == [] then null else $ports[] end) as $port
    | ([$pods[] | select(.sa == "\($caller.ns)/\($caller.sa)") | .labels]
       | if . == [] then [{}] else . end | unique[]) as $labels
    | scope($caller.ns; $labels) as $scope
    | select($scope.spec.egress)
    | select([$scope.spec.egress[].hosts[] | reaches($caller.ns; $policy; $port)] | any | not)
    | "\($caller.ns)/\($caller.sa) -> \($policy.metadata.namespace), port \($port // "any"): allowed by AuthorizationPolicy \($policy.metadata.name), but not in Sidecar \($scope.metadata.namespace)/\($scope.metadata.name)" ),

  ( $sidecars[]
    | .metadata as $m
    | .spec.egress | list[].hosts[]
    | select(endswith(".svc.cluster.local")) as $host
    | parse_host($m.namespace)
    | select($services["\(.ns)/\(.name)"] | not)
    | "Sidecar \($m.namespace)/\($m.name): host \($host) is not a Service in this repository" )
