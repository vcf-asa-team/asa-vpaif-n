#!/usr/bin/env bash
# Renders the agentgateway model resources from a catalog, as a Kubernetes List (JSON) on
# stdout. Same resources as resources/models.yaml, generated from data:
#   ./render-catalog.sh catalog.json | kubectl apply -f -
# Used by the blueprints (day 1 seeds the catalog, day-2 blueprints edit it and re-render).
# Needs only bash and jq. NOTE: no dollar-brace sequences in this file - the blueprint
# template engine would try to evaluate them.
#
# catalog.json:
#   { "namespace": "vmware-vks-agentgateway-system", "gateway": "agentgateway-proxy",
#     "fallback": "llama-3-1b",                      # model name that gets unmatched /v1 requests
#     "models": [ {
#        "name": "llama-3-3b",                       # backend, route rule and policy name
#        "model": "meta-llama/Llama-3.2-3B-Instruct",# the name clients send / upstream model
#        "host": "kourier-internal.knative-serving.svc.cluster.local", "port": 80,
#        "pathPrefix": "/v1",
#        "serviceHost": "llama-3-3b.runai-asa-project.svc.cluster.local",  # Host header (Knative)
#        "plainHttp": false,                         # true = plain HTTP proxy backend (static + URL rewrite), no LLM parsing or token counting
#        "provider": "openai",                       # ai.provider key; default openai
#        "tls": false, "insecureSkipVerify": false, "apiKeySecret": "",  # external providers: TLS (+ skip cert check) + Secret with key
#        "requestsPerMinute": 30, "burst": 5, "tokensPerMinute": 10000   # 0/absent = no limit
#     } ],
#     "mcpTargets": [ {"name": "web-search", "host": "10.0.0.5", "port": 8007, "path": "/mcp", "protocol": "StreamableHTTP"} ],
#     "mcpTools": ["web_search"],                    # tool allow-list (empty = all tools visible)
#     "kagent": true }                              # also create a kagent ModelConfig per model
set -euo pipefail
CATALOG="$1"

jq '
  def lbl: {"app.kubernetes.io/managed-by": "agw-catalog"};
  def ns: (.namespace // "vmware-vks-agentgateway-system");
  # route filters: plainHttp models rewrite host and path prefix, Knative models rewrite the Host header
  def rw($m): if ($m.plainHttp // false) then
      [{type: "URLRewrite", urlRewrite: ({hostname: $m.host} + (if $m.pathPrefix then {path: {type: "ReplacePrefixMatch", replacePrefixMatch: $m.pathPrefix}} else {} end))}]
    elif $m.serviceHost then [{type: "URLRewrite", urlRewrite: {hostname: $m.serviceHost}}]
    else [] end;
  . as $c
  | if ($c.models | length) == 0 and (($c.mcpTargets // []) | length) == 0 then {apiVersion: "v1", kind: "List", items: []} else
  (($c.models | length) > 0) as $hasModels
  | ($c.gateway // "agentgateway-proxy") as $gw
  | ($c.fallback // ($c.models[0].name)) as $fb
  | ($c.models | map(select(.name == $fb)) | .[0]) as $fbm
  | {apiVersion: "v1", kind: "List", items: (
      # one backend per model
      [ $c.models[] | . as $m
        | ($m.provider // "openai") as $prov
        | {apiVersion: "agentgateway.dev/v1alpha1", kind: "AgentgatewayBackend",
           metadata: {name: $m.name, namespace: ($c|ns), labels: lbl},
           spec: ((if ($m.plainHttp // false) then {static: {host: $m.host, port: ($m.port // 80)}}
                  else {ai: {provider: ({($prov): {model: $m.model}}
                 + (if $m.host then {host: $m.host, port: ($m.port // 80)} else {} end)
                 + (if $m.pathPrefix then {pathPrefix: $m.pathPrefix} else {} end))}} end)
                 + (if ($m.tls // false) or (($m.apiKeySecret // "") != "") then
                     {policies: ({}
                       + (if ($m.tls // false) then {tls: ({sni: $m.host} + (if ($m.insecureSkipVerify // false) then {insecureSkipVerify: "All"} else {} end))} else {} end)
                       + (if (($m.apiKeySecret // "") != "") then {auth: {secretRef: {name: $m.apiKeySecret}}} else {} end))}
                    else {} end))} ]
      # the /v1 route: one named rule per model, then the fallback
      + (if $hasModels then ( [ {apiVersion: "gateway.networking.k8s.io/v1", kind: "HTTPRoute",
           metadata: {name: "runai-models", namespace: ($c|ns), labels: lbl},
           spec: {parentRefs: [{name: $gw}],
             rules: (
               [ $c.models[] | . as $m | {name: $m.name,
                   matches: [{path: {type: "PathPrefix", value: "/v1"},
                              headers: [{name: "x-model", type: "Exact", value: $m.model}]}],
                   backendRefs: [{group: "agentgateway.dev", kind: "AgentgatewayBackend", name: $m.name}]}
                 + (if (rw($m) | length) > 0 then {filters: rw($m)} else {} end) ]
               + [ {name: "fallback",
                    matches: [{path: {type: "PathPrefix", value: "/v1"}}],
                    backendRefs: [{group: "agentgateway.dev", kind: "AgentgatewayBackend", name: $fb}]}
                   + (if (rw($fbm) | length) > 0 then {filters: rw($fbm)} else {} end) ])}} ]
      # static /v1/models
        + [ {apiVersion: "gateway.networking.k8s.io/v1", kind: "HTTPRoute",
           metadata: {name: "models-list", namespace: ($c|ns), labels: lbl},
           spec: {parentRefs: [{name: $gw}],
                  rules: [{matches: [{path: {type: "Exact", value: "/v1/models"}}]}]}},
          {apiVersion: "agentgateway.dev/v1alpha1", kind: "AgentgatewayPolicy",
           metadata: {name: "models-list-response", namespace: ($c|ns), labels: lbl},
           spec: {targetRefs: [{group: "gateway.networking.k8s.io", kind: "HTTPRoute", name: "models-list"}],
                  traffic: {headerModifiers: {response: {set: [{name: "content-type", value: "application/json"}]}},
                            directResponse: {status: 200,
                              headers: [{name: "content-type", value: "application/json"}],
                              body: ({object: "list", data: [ $c.models[] | {id: .model, object: "model", created: 1700000000, owned_by: "runai"} ]} | tojson)}}}},
          {apiVersion: "agentgateway.dev/v1alpha1", kind: "AgentgatewayPolicy",
           metadata: {name: "runai-routes", namespace: ($c|ns), labels: lbl},
           spec: {targetRefs: [{group: "gateway.networking.k8s.io", kind: "HTTPRoute", name: "runai-models"}],
                  backend: {ai: {routes: {"/v1/chat/completions": "Completions", "/v1/completions": "Completions", "*": "Passthrough"}}}}} ]
      ) else [] end)
      # MCP servers: one backend with a target per server, the /mcp route, optional tool allow-list
      + (if (($c.mcpTargets // []) | length) > 0 then
          [ {apiVersion: "agentgateway.dev/v1alpha1", kind: "AgentgatewayBackend",
             metadata: {name: "mcp-servers", namespace: ($c|ns), labels: lbl},
             spec: {mcp: {sessionRouting: "Stateful", failureMode: "FailOpen",
               targets: [ $c.mcpTargets[] | {name: .name, static: {host: .host, port: .port, path: (.path // "/mcp"), protocol: (.protocol // "StreamableHTTP")}} ]}}},
            {apiVersion: "gateway.networking.k8s.io/v1", kind: "HTTPRoute",
             metadata: {name: "mcp", namespace: ($c|ns), labels: lbl},
             spec: {parentRefs: [{name: $gw}],
               rules: [{name: "mcp", matches: [{path: {type: "PathPrefix", value: "/mcp"}}],
                        backendRefs: [{group: "agentgateway.dev", kind: "AgentgatewayBackend", name: "mcp-servers"}]}]}} ]
          + (if (($c.mcpTools // []) | length) > 0 then
              [ {apiVersion: "agentgateway.dev/v1alpha1", kind: "AgentgatewayPolicy",
                 metadata: {name: "mcp-tool-access", namespace: ($c|ns), labels: lbl},
                 spec: {targetRefs: [{group: "agentgateway.dev", kind: "AgentgatewayBackend", name: "mcp-servers"}],
                        backend: {mcp: {authorization: {action: "Allow",
                          policy: {matchExpressions: [ $c.mcpTools[] | "mcp.tool.name == \"" + . + "\"" ]}}}}}} ]
             else [] end)
         else [] end)
      # kagent ModelConfig per model (only when the catalog sets "kagent": true and kagent is installed)
      + (if ($c.kagent // false) then
          [ $c.models[] | . as $m | {apiVersion: "kagent.dev/v1alpha2", kind: "ModelConfig",
              metadata: {name: ("runai-" + $m.name), namespace: "kagent", labels: lbl},
              spec: {provider: "OpenAI", model: $m.model, apiKeySecret: "runai-gateway-key", apiKeySecretKey: "OPENAI_API_KEY",
                     openAI: {baseUrl: ("http://" + $gw + "." + ($c|ns) + ".svc.cluster.local:8080/v1")}}} ]
         else [] end)
      # kagent RemoteMCPServer pointing at the gateway mcp route (once, when kagent is on and an MCP server exists).
      # The Secret runai-gateway-auth (key Authorization = "Bearer <kagent key>") is created by apply-catalog.sh.
      + (if ($c.kagent // false) and (($c.mcpTargets // []) | length) > 0 then
          [ {apiVersion: "kagent.dev/v1alpha2", kind: "RemoteMCPServer",
             metadata: {name: "agentgateway-mcp", namespace: "kagent", labels: lbl},
             spec: {description: ("MCP tools exposed through agentgateway: " + ($c.mcpTargets | map(.name) | join(", "))),
                    url: ("http://" + $gw + "." + ($c|ns) + ".svc.cluster.local:8080/mcp"),
                    protocol: "STREAMABLE_HTTP",
                    headersFrom: [{name: "Authorization", valueFrom: {type: "Secret", name: "runai-gateway-auth", key: "Authorization"}}]}} ]
         else [] end)
      # per-model limits (only for models that set at least one)
      + [ $c.models[] | . as $m
          | select((($m.requestsPerMinute // 0) > 0) or (($m.tokensPerMinute // 0) > 0))
          | {apiVersion: "agentgateway.dev/v1alpha1", kind: "AgentgatewayPolicy",
             metadata: {name: ("runai-limits-" + $m.name), namespace: ($c|ns), labels: lbl},
             spec: {targetRefs: ([{group: "gateway.networking.k8s.io", kind: "HTTPRoute", name: "runai-models", sectionName: $m.name}]
                                 + (if $m.name == $fb then [{group: "gateway.networking.k8s.io", kind: "HTTPRoute", name: "runai-models", sectionName: "fallback"}] else [] end)),
                    traffic: {rateLimit: {local: (
                      (if ($m.requestsPerMinute // 0) > 0 then [{requests: $m.requestsPerMinute, unit: "Minutes", burst: ($m.burst // 1)}] else [] end)
                      + (if ($m.tokensPerMinute // 0) > 0 then [{tokens: $m.tokensPerMinute, unit: "Minutes"}] else [] end))}}}} ]
    )}
  end
' "$CATALOG"
