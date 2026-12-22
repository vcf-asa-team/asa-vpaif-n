# agentgateway on VKS (add-on)

Runs the VKS **agentgateway add-on** (add-on v3.8, agentgateway 1.3.1, Kubernetes
Gateway API mode) as a single OpenAI-compatible entry point in front of the models
served by Run:ai in the same VKS cluster. Installed with `kubectl`, not the `vcf addon`
CLI.

This is a different deployment from the standalone Helm chart in
[`../README.md`](../README.md): there is no `values.yaml` `config:` block and **no
admin UI or CLI** — everything is Kubernetes resources.

## How it fits together

Where each piece runs and what installs it:

```mermaid
flowchart LR
  subgraph sup["vSphere Supervisor"]
    inst["AddonConfig + AddonInstall<br/>gateway-install.yaml"]
  end
  subgraph vks["VKS guest cluster"]
    ctrl["agentgateway controller + CRDs<br/>namespace vmware-vks-agentgateway-system"]
    res["resources/ via kubectl apply -k<br/>gateway, models, mcp, security"]
    proxy["Proxy Deployment + LoadBalancer :8080<br/>created from the Gateway"]
    runai["Run:ai models as Knative services<br/>namespace runai-asa-project, behind Kourier"]
  end
  mcpsrv["MCP servers<br/>web-search :8007, draw-io :3001"]
  inst -->|"installs"| ctrl
  res -->|"watched by"| ctrl
  ctrl -->|"configures"| proxy
  proxy -->|"/v1"| runai
  proxy -->|"/mcp"| mcpsrv
```

What happens to a request (one base URL, `http://<gateway-ip>:8080`):

```mermaid
flowchart TB
  client["Clients: Open WebUI, curl, scripts, MCP clients"] --> listener["Gateway agentgateway-proxy<br/>listener :8080"]
  listener --> pre["model-header policy, runs before routing:<br/>copies the body's model into the x-model header"]
  pre --> match{"Route match<br/>path and x-model"}

  match -->|"GET /v1/models"| models["models-list route<br/>static JSON list, no backend"]
  match -->|"/v1 and x-model is the 1B model"| r1["rule llama-3-1b<br/>60 req/min, 20000 tokens/min"]
  match -->|"/v1 and x-model is the 3B model"| r3["rule llama-3-3b<br/>30 req/min, 10000 tokens/min"]
  match -->|"any other /v1 request"| fb["rule fallback<br/>shares the 1B limits"]
  match -->|"/mcp"| mcp["mcp route"]

  r1 --> b1["backend llama-3-1b"]
  fb --> b1
  r3 --> b3["backend llama-3-3b"]
  b1 --> kourier["kourier-internal.knative-serving:80<br/>Host header set per model"]
  b3 --> kourier
  kourier --> ks1["Knative service llama-3-1b<br/>Run:ai"]
  kourier --> ks3["Knative service llama-3-3b<br/>Run:ai"]

  mcp --> mb["backend mcp-servers<br/>tool filter: web_search, fetch_page_content, create_diagram"]
  mb --> ws["web-search MCP<br/>172.30.134.78:8007"]
  mb --> dio["draw-io MCP<br/>172.30.134.78:3001"]

  keys["runai-api-keys policy (drafted):<br/>Bearer key required"] -.-> r1
  keys -.-> r3
  keys -.-> fb
  keys -.-> mcp
```

The policies attach as follows: `model-header` and `frontend-limits` to the Gateway; the
per-model limits to one rule each (`sectionName`); `runai-routes` (marks chat/completions
as LLM calls so tokens are counted) to the `/v1` route; `runai-api-keys` to the `/v1`
and `/mcp` routes; `mcp-tool-access` to the MCP backend. `/v1/models` is open.

## What it does today

| Capability | How | Status |
|---|---|---|
| One base URL `http://<gateway-ip>:8080/v1` for several models | A `PreRouting` policy copies the request body's `model` into an `x-model` header; `HTTPRoute` rules match on it | Tested |
| Fallback for requests with no `model` in a JSON body (audio, images, GETs, unknown names) | Last `HTTPRoute` rule sends them to llama-3-1b | Tested |
| `GET /v1/models` listing all models | Static `directResponse` on its own route; content type forced to JSON (Open WebUI needs it) | Tested |
| Request rate limit | `traffic.rateLimit.local` with `requests` | Tested |
| LLM token budget | `traffic.rateLimit.local` with `tokens` | Tested alone |
| Different limits per model | One policy per model, each targeting a named `HTTPRoute` rule with `sectionName` | Tested |
| MCP server behind `/mcp` | `AgentgatewayBackend` `spec.mcp` + `HTTPRoute` | Tested (initialize, tools/list with the tool filter); tools/call not tried |
| Per-request cost tracking with a custom price catalog | `AgentgatewayParameters.spec.modelCatalog` + ConfigMap, placeholder rates | Drafted, untested |
| API key authentication on `/v1` and `/mcp` | `traffic.apiKeyAuthentication` (Secret-backed), `resources/security.yaml` | Drafted, untested |
| Cap `max_tokens` when the client omits it | `backend.ai.defaults` | Commented out, untested |

Tested means observed working on this cluster. Anything else in this file is from the
CRD schema (`kubectl explain`) or the docs and has **not** been tried here.

## Files

| File | Applied on | Contents |
|---|---|---|
| [`gateway-install.yaml`](gateway-install.yaml) | **Supervisor**, in the VKS cluster's Supervisor namespace | `AddonConfig` + `AddonInstall`: installs the controller and CRDs into `vmware-vks-agentgateway-system` |
| [`resources/kustomization.yaml`](resources/kustomization.yaml) | **VKS guest cluster** | Lists the four resource files below; `kubectl apply -k resources` applies them together |
| [`resources/gateway.yaml`](resources/gateway.yaml) | VKS guest cluster | Namespace, proxy parameters, model price catalog ConfigMap, `Gateway`, Gateway-level policies (`model-header`, `frontend-limits`) |
| [`resources/models.yaml`](resources/models.yaml) | VKS guest cluster | Llama backends, `/v1` and `/v1/models` routes, per-model limits |
| [`resources/mcp.yaml`](resources/mcp.yaml) | VKS guest cluster | MCP backend, `/mcp` route, tool filter |
| [`resources/security.yaml`](resources/security.yaml) | VKS guest cluster | `runai-api-keys` policy: API keys for `/v1` and `/mcp` (needs the Secret) |
| [`create-api-keys.ps1`](create-api-keys.ps1) / [`create-api-keys.sh`](create-api-keys.sh) | Your workstation, against the guest cluster | Generate random keys and create/update the `runai-api-keys` Secret |

## Install

### 1. Install the add-on (Supervisor)

Replace `<cluster-name>` and uncomment `namespace:` in `gateway-install.yaml`
(naming: `AddonConfig` = `<cluster-name>-agentgateway`, `AddonInstall` =
`agentgateway-<cluster-name>`).

```bash
# kubeconfig/context = the SUPERVISOR
kubectl apply -f gateway-install.yaml -n <supervisor-namespace>
kubectl get clusteraddon <cluster-name>-agentgateway -n <supervisor-namespace>
```

The `addons.kubernetes.vmware.com` CRDs exist only on the Supervisor. If you get
`no matches for kind "AddonConfig"`, you are pointed at the guest cluster.

### 2. Create the API key Secret (guest cluster)

`resources/security.yaml` (in the kustomization) protects `/v1` and `/mcp` with the
`runai-api-keys` policy, which reads a Secret of the same name. Create the Secret
**before** step 3, or every request to those routes is rejected. To skip API keys for
now, comment `security.yaml` out of `resources/kustomization.yaml` or set `mode:
Optional` in the policy.

**Generate keys and create the Secret in one step** (run against the guest cluster;
the keys are printed once and not saved anywhere):

```powershell
.\create-api-keys.ps1                                 # keys for open-webui and team-a
.\create-api-keys.ps1 -Names open-webui,alice,bob     # your own key names
.\create-api-keys.ps1 -Kubeconfig .\runai-asa-kubeconfig.yaml
.\create-api-keys.ps1 -PrintOnly                      # generate and print only
```
```bash
./create-api-keys.sh                       # same, bash (needs openssl)
./create-api-keys.sh open-webui alice bob
KUBECONFIG=./kubeconfig.yaml PRINT_ONLY=1 ./create-api-keys.sh
```

Each key looks like `sk-` plus 40 random hex characters. **Re-running replaces every
key** in the Secret, so use it to rotate, and update your clients afterwards.

**By hand**, with your own keys (the entry name is just a label, the value is the key):

```bash
kubectl create secret generic runai-api-keys -n vmware-vks-agentgateway-system \
  --from-literal=open-webui=<key1> --from-literal=team-a=<key2>
```

The plain-string value is the form shown in all the docs versions checked, not yet
confirmed on 1.3.1. If a correct key gets `401`, try the JSON form
`--from-literal=open-webui='{"key":"<key>"}'` and check the proxy log.

### 3. Apply the gateway resources (guest cluster)

```bash
# kubeconfig/context = the VKS guest cluster
cd resources
kubectl apply -k . --dry-run=server   # validate first
kubectl apply -k .
# one topic only, e.g.:  kubectl apply -f mcp.yaml
kubectl get gateway,httproute,agentgatewaybackend,agentgatewaypolicy -n vmware-vks-agentgateway-system
kubectl get svc -n vmware-vks-agentgateway-system           # proxy LoadBalancer IP
```

Check every policy is live — a policy can exist and do nothing:

```bash
kubectl get agentgatewaypolicy <name> -n vmware-vks-agentgateway-system \
  -o jsonpath='{.status.ancestors[0].conditions}'
```

`Accepted` and `Attached` must both be `True`.

## MCP server

`mcp-servers` (`AgentgatewayBackend`, `spec.mcp`) has two `static` targets, both
streamable-HTTP MCP servers with no authentication: `web-search-mcp`
(`172.30.134.78:8007/mcp`) and `draw-io-mcp` (`172.30.134.78:3001/mcp`). The `mcp`
`HTTPRoute` serves them together at `http://<gateway-ip>:8080/mcp`; `initialize` and
`tools/list` through the gateway work and list the tools from both. The route is protected
by the `runai-api-keys` policy (see API keys below) but has no rate limit.

**Every target must be routable from the proxy pod**, not just from your machine. A
server that works from a laptop can still fail from the guest cluster: a draw.io server
on `192.168.134.x` logged `upstream '<target>' failed during fanout, skipping: ... No
route to host (os error 113)` and its tools never appeared. Check the proxy log
(`kubectl logs deploy/agentgateway-proxy -n vmware-vks-agentgateway-system`) for
`mcp::handler` warnings when a server's tools are missing.

`failureMode`: with `FailOpen` a failing target is skipped (warning in the log, its
tools missing, the rest keep working); with `FailClosed` the whole call fails, which
makes the error visible. Both were tested; the file uses `FailOpen`.

Test `initialize` (add `-H "Authorization: Bearer <key>"` once API keys are on):

PowerShell:
```powershell
@'
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}
'@ | Set-Content -Encoding ascii mcp.json

curl.exe -i http://<gateway-ip>:8080/mcp -H "Content-Type: application/json" `
  -H "Accept: application/json, text/event-stream" --data-binary "@mcp.json"
```

bash:
```bash
cat > mcp.json <<'EOF'
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}
EOF

curl -i http://<gateway-ip>:8080/mcp -H "Content-Type: application/json" \
  -H "Accept: application/json, text/event-stream" --data-binary @mcp.json
```

List the tools. `tools/list` needs the session from `initialize`, so it takes three
requests, and each `initialize` starts a new session. Replies are `data: {...}` lines;
tool names are in `result.tools[].name`.

PowerShell:
```powershell
$gw = "http://<gateway-ip>:8080/mcp"
$h  = @("-H","Content-Type: application/json","-H","Accept: application/json, text/event-stream")
# with API keys on:  $h += @("-H","Authorization: Bearer <key>")

$resp = curl.exe -s -i $gw @h --data-binary "@mcp.json"        # initialize (above)
$sid = ($resp | Select-String -Pattern "(?i)^mcp-session-id:\s*(.+)$").Matches[0].Groups[1].Value.Trim()

'{"jsonrpc":"2.0","method":"notifications/initialized"}' | Set-Content -Encoding ascii notif.json
curl.exe -s $gw @h -H "mcp-session-id: $sid" --data-binary "@notif.json"

'{"jsonrpc":"2.0","id":2,"method":"tools/list"}' | Set-Content -Encoding ascii list.json
curl.exe -s $gw @h -H "mcp-session-id: $sid" --data-binary "@list.json"
```

bash:
```bash
gw=http://<gateway-ip>:8080/mcp
H=(-H "Content-Type: application/json" -H "Accept: application/json, text/event-stream")
# with API keys on:  H+=(-H "Authorization: Bearer <key>")

sid=$(curl -s -i "$gw" "${H[@]}" --data-binary @mcp.json \
  | awk -F': ' 'tolower($1)=="mcp-session-id"{print $2}' | tr -d '\r')

curl -s "$gw" "${H[@]}" -H "mcp-session-id: $sid" \
  -d '{"jsonrpc":"2.0","method":"notifications/initialized"}'
curl -s "$gw" "${H[@]}" -H "mcp-session-id: $sid" \
  -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
```

If the session id comes back empty, run the `initialize` call with `-i` and read the
`mcp-session-id` header by hand. An empty id usually means `initialize` failed (missing
`Content-Type` / `Accept` headers, or a key problem).

Tool access: the `mcp-tool-access` policy (`backend.mcp.authorization`, `action: Allow`,
CEL `mcp.tool.name == "..."`) exposes only `web_search`, `fetch_page_content` and `create_diagram`; other
tools are hidden from `tools/list` (tested). An `Allow` policy hides every unlisted
tool on the backend, including those of any target you add later. Use `action: Deny` to
block specific tools instead.

To add a server, add another entry under `targets` (unique `name`); tools from all
targets are exposed through the one `/mcp` endpoint. Not yet tried:
`tools/call` through the gateway (including a call to a hidden tool), per-identity rules with `backend.mcp`
authentication or authorization, and `selector` targets.

## API keys

`runai-api-keys` (`resources/security.yaml`, `traffic.apiKeyAuthentication`, `mode:
Strict`) requires `Authorization: Bearer <key>` on **`/v1/*`** (the `runai-models`
route) and **`/mcp`** (the `mcp` route), with one shared key list from the
`runai-api-keys` Secret (see install step 2 for the generator scripts). `/v1/models`
stays open because it is a separate route that only lists model names; add the
`models-list` route as a third `targetRef` to protect it too. The policy sets a
different field from `rateLimit`, so it merges with the per-model limits, and it is
independent of the MCP tool filter. Drafted, not yet tested on 1.3.1.

PowerShell:
```powershell
$gw = "http://192.168.16.154:8080"
curl.exe -s -o NUL -w "no key:    %{http_code}`n" $gw/v1/chat/completions -H "Content-Type: application/json" --data-binary "@body.json"
curl.exe -s -o NUL -w "good key:  %{http_code}`n" $gw/v1/chat/completions -H "Authorization: Bearer <key>" -H "Content-Type: application/json" --data-binary "@body.json"
curl.exe -s -o NUL -w "mcp none:  %{http_code}`n" $gw/mcp -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream" --data-binary "@mcp.json"
curl.exe -s -o NUL -w "mcp key:   %{http_code}`n" $gw/mcp -H "Authorization: Bearer <key>" -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream" --data-binary "@mcp.json"
```

bash:
```bash
gw=http://192.168.16.154:8080
curl -s -o /dev/null -w "no key:    %{http_code}\n" $gw/v1/chat/completions -H "Content-Type: application/json" --data-binary @body.json
curl -s -o /dev/null -w "good key:  %{http_code}\n" $gw/v1/chat/completions -H "Authorization: Bearer <key>" -H "Content-Type: application/json" --data-binary @body.json
curl -s -o /dev/null -w "mcp none:  %{http_code}\n" $gw/mcp -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream" --data-binary @mcp.json
curl -s -o /dev/null -w "mcp key:   %{http_code}\n" $gw/mcp -H "Authorization: Bearer <key>" -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream" --data-binary @mcp.json
```

Expected `401`, `200`, `401`, `200`. MCP clients (Open WebUI, MCP Inspector, scripts)
must send the same header (see the `tools/list` examples in the MCP section). Open
WebUI takes the key in the connection's API key field.

To rotate or add a key, re-run the script (it replaces the whole Secret, so include
every name you still need).

## Per-model limits

The rules in the `runai-models` `HTTPRoute` are named (`llama-3-1b`, `llama-3-3b`,
`fallback`). Each model has its own policy whose `targetRefs` point at its rule:

```yaml
targetRefs:
  - group: gateway.networking.k8s.io
    kind: HTTPRoute
    name: runai-models
    sectionName: llama-3-3b      # the rule name
```

- `runai-limits-llama-3-1b` covers the `llama-3-1b` **and** `fallback` rules (the
  fallback also goes to llama-3-1b, so it shares that budget): 60 requests/min
  (burst 10), 20000 tokens/min.
- `runai-limits-llama-3-3b` covers the `llama-3-3b` rule: 30 requests/min (burst 5),
  10000 tokens/min.
- No separate HTTPRoute per model is needed. Check each policy shows `Accepted` and
  `Attached` = `True`.
- Limits refill continuously, so a slow test passes more than burst + rate (a run of
  80 requests over about a minute allowed 65 on the 3b limits). Send test requests
  quickly to see the cut-off.
- A model with no policy of its own has no limit. Delete any old route-wide
  `runai-limits` policy, or it applies to every rule.

## Adding a model

1. Add an `AgentgatewayBackend` (copy `llama-3-3b`): set `model` to the upstream model
   name. The backend host is the Knative/Kourier gateway; the per-model Host header is
   set by the route (next step).
2. Add a **named** rule to the `runai-models` `HTTPRoute`, **above the fallback rule**: `x-model`
   header value = the model name clients send, `urlRewrite.hostname` = the model's
   Knative service host (`<name>.<namespace>.svc.cluster.local`), and the new backend.
3. Add the model id to the JSON `body` of the `models-list-response` policy.
4. Add a `runai-limits-<model>` policy with `sectionName` set to the new rule name.

## Testing

Replace `192.168.16.154` with your proxy IP. On PowerShell, send the body from a file
(inline JSON loses its quotes). With API keys enabled, add `-H "Authorization: Bearer
<key>"` to the chat/completions call.

PowerShell:
```powershell
@'
{"model":"meta-llama/Llama-3.2-1B-Instruct","messages":[{"role":"user","content":"hi"}],"max_tokens":50}
'@ | Set-Content -Encoding ascii body.json

curl.exe -s http://192.168.16.154:8080/v1/models
curl.exe -s http://192.168.16.154:8080/v1/chat/completions `
  -H "Content-Type: application/json" --data-binary "@body.json"
```

bash:
```bash
cat > body.json <<'EOF'
{"model":"meta-llama/Llama-3.2-1B-Instruct","messages":[{"role":"user","content":"hi"}],"max_tokens":50}
EOF

curl -s http://192.168.16.154:8080/v1/models
curl -s http://192.168.16.154:8080/v1/chat/completions \
  -H "Content-Type: application/json" --data-binary @body.json
```

| Test | Expect |
|---|---|
| Send each model name | Response `model` matches the one requested |
| Send an unknown model name | Answered by llama-3-1b (fallback) |
| Send many requests quickly to one model (e.g. >35 to llama-3-3b) | `429` for that model only, log shows `reason=RateLimit`; the other model still answers |
| Send requests until the token budget is used in a minute | `429` after the request that crosses the budget (charged after the response) |
| With API keys: no key, wrong key, right key (`Authorization: Bearer <key>`) | `401` / `401` / `200`, on `/v1/chat/completions` and on `/mcp`; `/v1/models` stays open |
| Open WebUI, connection URL `http://<ip>:8080/v1` | Models appear |

Proxy logs: `kubectl logs deploy/agentgateway-proxy -n vmware-vks-agentgateway-system`.
Metrics: proxy `:15020/metrics`, controller `:9092/metrics` (port-forward).

## Lessons learned (read before debugging)

- **`backend.ai.routes` keys match the end of the request path.** `"/v1"` does not
  match `/v1/chat/completions`, so the request falls to `"*": Passthrough`, is never
  parsed, and **no model or token fields are logged and token limits never count**.
  Use the full paths (`/v1/chat/completions`, `/v1/completions`). `protocol=llm` in the
  log does not prove parsing is on.
- **Policies replace, not merge, within one field.** Two policies that set `rateLimit`
  on the same or an overlapping target do not combine; a route-level one replaces a
  Gateway-level one. Keep all rate-limit entries for a target in one policy. Policies
  aimed at different `sectionName` rules do not overlap. Different fields
  (`rateLimit`, `apiKeyAuthentication`, ...) on the same target do merge.
- **Token limits are charged after the response.** The request that crosses the budget
  succeeds; later ones get `429`. Large `max_tokens` can overshoot.
- **Local limits are per proxy replica and shared by every caller.** With N replicas
  the effective limit is N times the setting; there is no per-user limit.
- **`directResponse.headers` did not appear on the response**; the content type is set
  with `traffic.headerModifiers` instead.
- **Supervisor ClusterIPs (10.24.x.x) are not routable from the guest cluster**
  ("No route to host"). Use an in-cluster Service host or an address the guest
  cluster can reach.
- **Pod Security `restricted`:** the proxy pod needs `seccompProfile: RuntimeDefault`,
  set through `AgentgatewayParameters` and referenced from the `Gateway`.
- **Renaming a policy or route leaves the old object running.** Delete the old one.
- On PowerShell, send JSON with `--data-binary "@file"` or `Invoke-RestMethod`.
- **Open WebUI with tools on gives blank or odd replies from the small Llama models.**
  With native function calling Open WebUI sends its built-in tools (`create_task`,
  `write_note`, ...) and the 3B model answers with tool calls, or JSON written as plain
  text, instead of an answer. Turning tools off for the chat fixed it; the gateway was
  not the cause. Tool calling on these models also needs vLLM's tool-call parser turned
  on in the Run:ai deployment.

## More capabilities to try

From the `AgentgatewayPolicy` `kubectl explain` output. None are configured here yet.
Field paths are under `spec`; `traffic` policies target a `Gateway` or `HTTPRoute`.

### Authentication and access (`traffic`)
- `apiKeyAuthentication` — drafted in `resources/security.yaml` (on `/v1` and `/mcp`). `location` can read a
  header (with `prefix`), cookie, query parameter or CEL `expression`; `mode` is
  `Strict`/`Permissive`/`Optional`; keys come from `secretRef` (one Secret) or
  `secretSelector` (`matchLabels`, several Secrets). 1.3.1 has no ConfigMap selector.
  Whether a key can carry metadata (for example `user_id`, readable as `apiKey.user_id`
  in CEL) is not in the schema and is untested here.
- `basicAuthentication` — username/password (`users`, `secretRef`, `realm`).
- `jwtAuthentication` — `providers[]` with `issuer`, `audiences`, `jwks` (inline or
  remote). Has an `mcp` block (`provider`: Auth0/Keycloak/Okta, `clientId`,
  `resourceMetadata`) for MCP auth.
- `extAuth` — delegate to an external auth service (gRPC or HTTP), with `cache`,
  `forwardBody` and `failureMode`.
- `authorization` — `Allow`/`Deny`/`Require` rules as CEL `matchExpressions`, e.g. per
  team or per model once you have identities.

### Limits and resilience (`traffic`)
- `rateLimit.global` — shared, per-key limits via an external rate-limit service
  (`backendRef`, `domain`, `descriptors[]` with CEL `entries` and `unit: Requests|Tokens`).
  This is the route to per-user or per-team token budgets. Needs a service you deploy
  (Redis and an Envoy-style rate-limit service). Schema on 1.3.1: `backendRef` and
  `domain` (required), `descriptors[]` with `entries[]` (`name`, CEL `expression`), `unit`
  and an optional `cost` (a CEL expression for how much one request counts against
  the descriptor: the API reference says it defaults to 1 for `Requests` and to the total
  token count for `Tokens`; only on `global`, not on `local`), and `failureMode` (`FailClosed`/`FailOpen`).
- `rateLimit.local[]` has only `requests`, `tokens`, `burst` and `unit`
  (`Seconds`/`Minutes`/`Hours`), checked with `kubectl explain` on 1.3.1. There is **no
  per-key option on local limits** (the upstream docs mention a `key` field; it does not
  exist in this version), so per-API-key limits need `rateLimit.global`.
- `timeouts.request`, `retry` (`attempts`, `backoff`, `codes`, `condition`),
  `buffer` (request/response `maxBytes`).
- `frontend.http` — `maxBufferSize`, `http1IdleTimeout`, `maxConnectionDuration`,
  `http1MaxHeaders`, HTTP/2 window and frame settings.

### Request and response shaping (`traffic`)
- `headerModifiers` (request/response `add`/`set`/`remove`), `hostRewrite`,
  `transformation` (headers, `body` and `metadata` via CEL, plus `conditional`),
  `directResponse` (status, headers, body, `bodyExpression`, `conditional`),
  `cors`, `csrf`, `extProc` (external processing with body modes), and `phase`
  (`PreRouting` to influence routing, `PostRouting` default).

### LLM features (`backend.ai`)
- `promptGuard.request` / `promptGuard.response` — `regex` (`Mask` or `Reject`, with
  `builtins`), `webhook` (with `failureMode`), `bedrockGuardrails`,
  `googleModelArmor`, `openAIModeration`, or a fixed `response` (message + status).
- `prompt.prepend` / `prompt.append` — inject system or other messages into every request.
- `modelAliases` — map client-facing names to upstream model names.
- `defaults` (set a field only if absent) and `overrides` (always set) — e.g.
  `max_tokens`.
- `promptCaching`, `transformations` (CEL on request fields), `streaming`, and
  per-path `routes` types (`Completions`, `Passthrough`; other types not checked).
- The same `ai` block can also be set per backend, under `AgentgatewayBackend`
  `spec.policies.ai` (see Backend types below).

### Proxy settings (`AgentgatewayParameters.spec`)
Field names below come from `kubectl explain agentgatewayparameters.spec --recursive` on
1.3.1. Only `deployment` (the seccomp overlay) and `modelCatalog` (drafted) are used
here; the values in the examples are untested. The `Gateway` points at this resource
through `infrastructure.parametersRef`, and a change here can roll the proxy pod. A bad
object can leave the Gateway unprogrammed (`kubectl get gateway agentgateway-proxy -o
yaml`, then check the conditions).

| Field | What it does | Useful here for |
|---|---|---|
| `modelCatalog.sources[].configMap` (`name`, `key`) | Custom price catalog for per-request cost tracking (USD in logs, traces, metrics). Only honoured on a Gateway-level parameters object. | Pricing the Run:ai Llamas; drafted with placeholder rates in `resources/gateway.yaml` |
| `logging` (`level`, `format` `json`/`text`) | Proxy log level and format | `level: debug` while troubleshooting routing or MCP targets; `json` for log shipping |
| `deployment` (`metadata`, `spec`) | Overlay on the proxy Deployment | Already used for `seccompProfile`; also where replicas, affinity or tolerations would go |
| `horizontalPodAutoscaler`, `podDisruptionBudget` | Overlays that add an HPA or PDB for the proxy | Availability. **More replicas change the local rate limits**: each replica counts separately, so limits multiply by the replica count |
| `service` (`metadata`, `spec`) | Overlay on the generated LoadBalancer Service | Annotations for the load balancer, or a fixed address so the gateway IP (`192.168.16.154` here) stops depending on allocation. What VKS accepts here is untested |
| `resources`, `image` (`registry`, `repository`, `tag`, `digest`, `pullPolicy`) | Proxy CPU/memory and image | Sizing the proxy; pointing at a private registry copy |
| `env` | Extra environment variables (plain, ConfigMap, Secret, field and resource refs) | Passing settings or secrets to the proxy |
| `serviceAccount` (`metadata`, `spec`) | Overlay on the proxy ServiceAccount | Annotations, image pull secrets |
| `shutdown` (`min`, `max`, both required) | Graceful shutdown window | Letting long LLM streams finish when the proxy restarts |
| `istio` (`enabled`, `trustDomain`, `network`, ...) | Istio integration settings | Not relevant unless the cluster runs Istio |
| `rawConfig` | Raw proxy configuration | Escape hatch; untried |

An example of settings worth trying (untested):

```yaml
spec:
  logging:
    level: info
    format: json
  deployment:
    spec:
      replicas: 2        # remember the local rate limits then count per replica
```

### Upstream connection (`backend`, from the policy and backend schemas)
Backend policies (`spec.backend` in an `AgentgatewayPolicy`, or `spec.policies` inside
an `AgentgatewayBackend`) control how the proxy connects to a destination. They can
target a `Gateway`, `Route` (optionally one rule via `sectionName`), `Service` or
`Backend`. Precedence is `Gateway` < `Listener` < `Route` < `Route Rule` <
`Backend`/`Service`, merged field by field with no deep merge.
- `tls` — `sni`, `insecureSkipVerify` (`All`/`Hostname`), `caCertificateRefs`,
  `mtlsCertificateRef`, `verifySubjectAltNames`, `alpnProtocols`, `keyExchangeGroups`.
- `auth` — `key`, `secretRef`, `passthrough`, AWS, Azure or GCP; `location` can place
  the credential in a header (with `prefix`), cookie or query parameter. Use this to
  send an upstream API key.
- `http` (`requestTimeout`, `version` HTTP1/HTTP2), `tcp` (`connectTimeout`,
  `keepalive`), `tunnel` (via another backend), `transformation`, `extAuth`.
- `health` — passive eviction of a failing backend: `unhealthyCondition` (CEL),
  `eviction.consecutiveFailures`, `duration`, `healthThreshold`, `restoreHealth`.

### Backend types (`AgentgatewayBackend.spec`, one of)
This README uses `ai.provider` with `openai` + `host`/`port`/`pathPrefix`.
- `ai.provider` — one provider: `openai`, `anthropic`, `gemini`, `vertexai`, `bedrock`,
  `azure`, `azureopenai`, or `custom` (`backendRef` plus `formats[]` of type
  `Completions`, `Embeddings`, `Messages`, `AnthropicTokenCount`, ...; a possible
  alternative to `openai` + `host` for self-hosted models).
- `ai.groups[].providers[]` — several named providers in groups. Likely for failover
  or load balancing between models; the ordering rules are not in the schema.
- `mcp` — an MCP server backend, **available in this version**. `targets[]` each have a
  `name` and either `static` (`host`, `port`, `path`, `protocol` `SSE`/`StreamableHTTP`,
  optional per-target `policies`) or `selector` (match Kubernetes `services` and
  `namespaces` by label). Also `failureMode` (`FailClosed`/`FailOpen`) and
  `sessionRouting` (`Stateful`/`Stateless`). Clients reach it through an `HTTPRoute`
  like the model backends. In use here as `mcp-servers` on `/mcp` (see below).
- `a2a` (`host`, `port`) — agent-to-agent traffic.
- `aws.agentCore` (`agentRuntimeArn`, `qualifier`), `dynamicForwardProxy`, and `static`
  (`host`, `port`, `unixPath`).
- A backend can also carry its own `policies` (`ai`, `auth`, `tls`, `http`, `tcp`,
  `health`, `transformation`, `extAuth`, `mcp`, `tunnel`). For example
  `policies.ai.defaults` sets `max_tokens` for one model without a separate policy.

### MCP policies (`backend.mcp`)
- `authentication` — `provider` (`Auth0`/`Keycloak`/`Okta`), `issuer`, `audiences`,
  `clientId`, `mode` (`Strict`/`Permissive`/`Optional`), `jwks` (`backendRef`, `jwksPath`,
  `cacheDuration`; required), `resourceMetadata`.
- `authorization` — `action` `Allow`/`Deny`/`Require` with CEL `matchExpressions`, for
  example to allow only certain tools per identity.
- `guardrails.processors[]` — send MCP methods to a remote service
  (`remote.backendRef`, `failureMode`, `allowedRequestHeaders`, `metadata`).

### Not yet checked
- `AgentgatewayParameters` options other than the seccomp overlay were listed with
  `kubectl explain` on 1.3.1 but are not configured here (see "Proxy settings" above).
- Observability: access-log and tracing settings under `frontend` (only `frontend.http`
  was inspected).
- `tools/call` through `/mcp`, and how multiple MCP targets present
  their tools (prefixing or merging) in one backend.

## Unverified items in `resources/`

- The `AgentgatewayParameters` overlay path (`spec.deployment...`) works on this cluster
  (the proxy runs), but its exact schema was not checked.
- `frontend-limits`: `maxBufferSize` is listed as an object in `explain`; if apply rejects the integer,
  use a quantity string such as `"100Mi"`.
- Upstream TLS and client mTLS are not configured (the add-on pins controller
  volumes empty).
- Whether the `tokens` entry trips on its own inside the combined per-model list
  (the request limit was the one observed).
- `runai-api-keys` (`security.yaml`; the Secret format and both routes) and the `max_tokens` default.

## Remove

```bash
kubectl delete -k resources                         # guest cluster (or -f one file)
kubectl delete secret runai-api-keys -n vmware-vks-agentgateway-system   # not part of the kustomization
kubectl delete -f gateway-install.yaml -n <supervisor-namespace>   # Supervisor
```
