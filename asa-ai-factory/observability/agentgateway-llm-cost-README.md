# agentgateway LLM Usage and Estimated Cost Dashboard

`agentgateway-llm-cost-dashboard.json` is a Grafana dashboard for the token-usage
metric exposed by the agentgateway proxy in the VKS add-on setup
([`../gateway/`](../gateway/README.md)). It turns token
counts into an **estimated** dollar spend using prices you set in two dashboard variables.

**Tested in Grafana** against a live cluster for the gateway panels. The kagent tool-call
row was added later and is not yet checked. If a panel shows No data, check the metric and
label names first (see "Metric names" below).

## Panels

- **Estimated spend (selected time range)** — total USD, input tokens, output tokens,
  requests, and a fixed last-24h spend; plus a table of tokens and spend per model.
- **Spend over time** — estimated USD per hour and per 5 minutes, stacked by model.
- **Request totals by model** — a donut chart of the share of requests per model over the
  selected time range, and stacked bars of requests per 5 minutes by model. The counts come
  from the `_count` of the token-usage metric (one per request that reported usage), so
  requests that failed before returning a usage figure are not included.
- **Requests by HTTP status** — stat tiles (all, 2xx, 401/403, 429, 5xx), a donut chart and
  stacked bars by status (200, 401, 429, ...), requests per second by status, and a table by
  route and status. These use `agentgateway_requests_total`, which counts every request
  including the ones rejected by the API key policy (401) or the rate limits (429). That
  metric has no model label, so these panels filter by the **Route** variable (for example
  `runai-models`, `mcp`) instead of **Model**. Status colours: 2xx green, 401/403 orange,
  429 red, 5xx purple.
- **Requests by reason** — a donut chart by the metric's `reason` label, stacked bars by status
  and reason, and a table by route, status and reason, to tell apart for example a rate-limit
  429 from an upstream error. The `reason` label comes from a third-party demo and is not
  in the official docs, so it may not exist on this build; in that case these panels show one
  unlabelled series. Check it first (see "Metric names").
- **Token usage** — tokens/sec by type and by model, average tokens per request,
  requests/sec by model, and output tokens per request by model (useful for choosing a
  `max_tokens` default and sizing per-model token limits).
- **kagent: Kubernetes tool calls** — stat tiles (calls, failed calls, failure rate, registered
  tools), a donut chart of calls by tool, and stacked bars of calls and failures per 5
  minutes by `tool_name`. They use the kagent tool server's metrics
  (`kagent_tools_mcp_invocations_total`, `kagent_tools_mcp_invocations_failure_total`,
  `kagent_tools_mcp_registered_tools`, job `kagent-tools-metrics`), which need
  `../gateway/kagent/kagent-monitoring.yaml`. These panels ignore the Model,
  Route and price variables. The failure counter has no series until a call fails, so the
  failure panels stay empty or show 0 until then. Added after the rest; not yet checked in Grafana.

## Requirements

- The proxy scraped by Prometheus: `resources/monitoring.yaml` in the VKS add-on folder
  is a draft `PodMonitor` for port 15020 (see "Metrics and Grafana" in that README).
- A Prometheus datasource in Grafana that can read that Prometheus. For a Grafana in another
  cluster, `resources/prometheus-expose.yaml` is a draft Service that exposes it (restrict
  it by source address; Prometheus has no authentication).

Import the JSON (Dashboards > New > Import), then pick the Prometheus datasource in the
**Datasource** variable.

## Pricing

agentgateway exposes tokens, not dollars, so cost is computed as
`input tokens / 1e6 x input price + output tokens / 1e6 x output price`.

- **Input price** and **Output price** are textbox variables at the top (USD per 1M tokens).
  The defaults, 0.02 and 0.04, are **placeholders**.
- The prices apply to every model currently selected in the **Model** variable. To price
  models differently, select one model at a time, or edit the spend queries (the pattern is
  one `sum(increase(...{gen_ai_request_model="<model>"...}))` term per model, each with its
  own price).
- Keep the prices in step with the placeholder rates in the `runai-model-costs` ConfigMap
  (`resources/gateway.yaml`), which the proxy uses for its own per-request cost field.

## Metric names

**Status and reason panels:** `agentgateway_requests_total` (a counter) with `status` and `route` labels (and `reason`, unconfirmed), as shown in
the agentgateway docs' example queries. The label list is not given in one place in the docs and a
third-party demo mentions a `reason` label that I could not confirm, so check yours:

```bash
curl -s http://localhost:15020/metrics | grep agentgateway_requests_total
```

If the status or route label is named differently, or the `route` values look different from
what you expect, the **Route** variable and these panels need the same edit.

**Token and spend panels:**

Built against `agentgateway_gen_ai_client_token_usage` (a histogram, so `_sum` is total tokens
and `_count` is the number of observations) with labels `gen_ai_token_type`,
`gen_ai_request_model` and `gen_ai_response_model`, as named in the agentgateway docs. Confirm on
the proxy:

```bash
kubectl port-forward deploy/agentgateway-proxy -n vmware-vks-agentgateway-system 15020
curl -s http://localhost:15020/metrics | grep token_usage
```

If the token-type values are not `input` and `output`, change the hidden variables
`token_in` and `token_out` (Dashboard settings > Variables). If the metric or label names differ,
the queries need the same edit.

## Caveats

- Counters reset when the proxy pod restarts; the queries use `increase()`, which handles
  that. Totals only reach as far back as Prometheus retention (about 10 days by default
  in kube-prometheus-stack).
- Requests that fail, or backends that do not return usage data, are not counted.
- Rate panels use a fixed `[5m]` window rather than `$__rate_interval`, as in the vLLM
  dashboard here, so they do not depend on the datasource's scrape-interval setting.
- This is an estimate, not an invoice.
