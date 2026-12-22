# AI Factory

A private AI stack on VCF: GPU Kubernetes clusters running NVIDIA Run:ai, with an OpenAI-compatible
AI Gateway (the VKS agentgateway add-on) in front of the models, plus kagent agents, MCP servers,
API keys, rate and token limits, and observability. Built for VCF Automation 9.1 and VKS 3.8.

**Status: draft.** Tested by hand on agentgateway 1.3.1 and kagent 0.10.7. Expect fixes on first use.

## Layout

| Folder | What is in it |
|---|---|
| [`blueprints/`](blueprints/README.md) | VCF Automation cloud templates. The Run:ai cluster blueprints (Control-Plane, Phase 2, Combined) install the gateway and kagent on day 1. The `AI-Gateway-*` blueprints are day 2: add a model, add a provider, set limits, manage API keys, add an MCP server. |
| [`gateway/`](gateway/README.md) | The gateway itself: manifests (`resources/`), TLS, OIDC test, kagent values, demo page. `standalone/` has the non-VKS agentgateway install. |
| [`gateway/toolkit/`](gateway/toolkit) | The scripts behind the blueprints: catalog renderer, apply and edit scripts, bootstrap, and the two generators below. |
| [`observability/`](observability/agentgateway-llm-cost-README.md) | Grafana dashboard for LLM token and cost metrics. |

## How the pieces fit

- The gateway is described by a **catalog** (ConfigMap `agw-catalog` in the cluster): models, MCP servers, limits.
  `render-catalog.sh` turns it into the Gateway API and agentgateway resources; `apply-catalog.sh` applies and prunes them.
- Day 1 stores the scripts in the cluster (ConfigMap `agw-toolkit`). Each day-2 blueprint reads that ConfigMap,
  edits the catalog and re-applies it. The scripts are written once in `gateway/toolkit/` and embedded into the blueprints.

## Regenerating the blueprints

After editing anything in `gateway/toolkit/`, `gateway/resources/security.yaml`, `gateway/resources/monitoring.yaml`
or `gateway/kagent/`, run from the repository root:

```
python3 asa-ai-factory/gateway/toolkit/embed-toolkit.py asa-ai-factory/blueprints/AI-Kubernetes-cluster-with-NVIDIA-Run-ai.yaml          cciRunaiInstallJob
python3 asa-ai-factory/gateway/toolkit/embed-toolkit.py asa-ai-factory/blueprints/AI-Kubernetes-cluster-with-NVIDIA-Run-ai-Combined.yaml cciRunaiClusterJob
python3 asa-ai-factory/gateway/toolkit/make-day2.py
```

Do not put a dollar-brace sequence in those files: the blueprint engine would evaluate it (both scripts refuse).

## Existing clusters

A cluster built before a toolkit change keeps its old scripts. Refresh them with:

```
kubectl create configmap agw-toolkit -n vmware-vks-agentgateway-system \
  --from-file=gateway/toolkit/render-catalog.sh --from-file=gateway/toolkit/apply-catalog.sh \
  --from-file=gateway/toolkit/catalog-edit.sh --dry-run=client -o yaml | kubectl apply -f -
```
