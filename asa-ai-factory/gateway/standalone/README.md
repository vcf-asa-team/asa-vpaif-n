# agentgateway (standalone)

Helm values for solo.io's [agentgateway](https://agentgateway.dev) standalone chart,
v1.7.0, configured to route LLM traffic to a model served internally by PAIS Model
Runtime (see [`../../../workshop/blueprints/Deploy-Model-Endpoint.yaml`](../../../workshop/blueprints/Deploy-Model-Endpoint.yaml)),
with the built-in admin UI enabled on its own port.

## Install

```bash
helm install agentgateway oci://cr.agentgateway.dev/charts/agentgateway-standalone \
  --version 1.7.0 -n agentgateway --create-namespace -f values.yaml
```

## Before you deploy

[`values.yaml`](values.yaml)'s `config.llm.models[0]` is specific to this lab — update it
to match your environment:

- `name` — must match the `spec.routingName` set on the `ModelEndpoint` you deployed via
  `Deploy-Model-Endpoint.yaml` (or whatever routing name your PAIS Model Runtime model
  answers to).
- `params.baseUrl` — the PAIS Model Runtime API host for your environment (replace the
  placeholder `https://pais91.pse.lab`).
- `provider.custom.formats[0].path` — PAIS's OpenAI-compatibility path. Confirm it against
  the sample `curl` printed in `Deploy-Model-Endpoint.yaml`'s deployment overview output
  for the model you deployed.
- `params.apiKey` — only needs to be a real secret if your PAIS deployment enforces auth
  on that endpoint; this lab's does not.

## Using it

Once deployed, two Services are created (both `LoadBalancer` by default — see
`gateway.service` / `gateway.extraServices` in `values.yaml` if you'd rather use
`ClusterIP` + port-forward):

- Port `80` → the gateway's LLM route (port `4000` inside the pod). Point OpenAI-compatible
  clients (Open WebUI, LiteLLM, `curl`) at `http://<gateway-ip>/v1/chat/completions`.
- Port `4001` (the `ui` extra service) → the agentgateway admin UI, for adding/editing
  routes and backends without re-running Helm.

`mode: readonly` means the config in `values.yaml` is the source of truth — UI edits won't
persist across a Helm upgrade unless you switch `mode` to `database` and set
`database.postgres.url`.
