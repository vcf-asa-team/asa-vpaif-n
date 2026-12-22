# Advanced Services Workshop Blueprints

This directory contains standalone VCF Automation Cloud Templates for the workshop.

> The AI Kubernetes cluster with NVIDIA Run:ai blueprints (Control-Plane, Phase 2, Combined) and the AI Gateway
> day-2 blueprints moved to [`../../asa-ai-factory/blueprints/`](../../asa-ai-factory/blueprints/README.md).

## Blueprints

| File | Purpose |
|---|---|
| `NVIDIA-Nemotron-OCR.yaml` | Standalone single-VM blueprint (no Kubernetes). Deploys a GPU-enabled Deep Learning VM that runs NVIDIA's Nemotron-OCR NIM container directly via Docker. See [NVIDIA Nemotron-OCR VM](#nvidia-nemotron-ocr-vm) below. |
| `Deploy-Model-Endpoint.yaml` | Standalone blueprint (no VM/Kubernetes provisioning). Deploys a `ModelEndpoint` custom resource into an existing Supervisor namespace, serving one of a few preset LLMs via vLLM or llama.cpp behind PAIS Model Runtime's OpenAI-compatible API. See [Deploy Model Endpoint](#deploy-model-endpoint) below. |

## NVIDIA Nemotron-OCR VM

`NVIDIA-Nemotron-OCR.yaml` is unrelated to the Run:ai cluster blueprints (now in `asa-ai-factory/blueprints/`) — it's a
single-VM deployment (no Kubernetes) using the same `VirtualMachine`/`VirtualMachineService`
VM Operator pattern as the other DL workload blueprints in this repo (`open-webui`,
`librechat`).

### What it deploys

- One GPU-enabled Deep Learning VM (`vmClassName` input: `gpu-a100-small-8c`,
  `gpu-l40s-large-48c`, `gpu-rtx6-large-48c`, `gpu-rtx6-med-24c`, or `gpu-rtx6-small-8c`)
  plus an additional data disk (`dataStorageSize`, 32Gi–512Gi) mounted at `/opt/data`.
- On first boot, cloud-init (`dl_app.sh`) trusts the internal Harbor registry, then runs
  NVIDIA's `nemotron-ocr-v1` NIM container directly via `docker run --gpus all`, serving its
  OpenAI-style inference API on port 8000. The NIM model cache persists to the mounted data
  disk (`/opt/data/model-store`) across container restarts.
- A `VirtualMachineService` (LoadBalancer) exposes:
  - SSH (22) — always
  - the NIM inference API (8000) — always
  - DCGM Exporter / GPU telemetry (9400) — only if `exposeDCGM` is left on (default `true`)

### Inputs

| Input | Purpose |
|---|---|
| `vmClassName` | GPU VM class/size |
| `dataStorageSize` | Size of the `/opt/data` data disk (NIM model cache lives here) |
| `password` | Password for the `vmware` user |
| `sshPublicKeys` | SSH public key(s) for the `vmware` user |
| `exposeDCGM` | Whether DCGM GPU metrics are reachable externally (port 9400) vs. localhost-only |

### Accessing it

The deployment overview output gives the VM's LoadBalancer IP and per-service ports directly
(`ssh vmware@<ip>`, inference API at `<ip>:8000`, DCGM at `<ip>:9400` if enabled). No DNS, TLS,
or Run:ai-specific setup is required — unlike the Kubernetes/Run:ai blueprints, this one
has no dependency on the other two and can be deployed completely independently.

### Things specific to this environment

- Depends on the `vpaif_dlvm_properties` property group (`.harbor` for the registry
  address/image path, plus `.NGC_API_KEY`, `.hfToken`, `.paisApiToken`, `.storageClass`,
  `.vmiImageName`) and on `namespaceName`/`vmClassName` matching your environment — see
  [Before you deploy](#before-you-deploy-required) at the top of this file.
- Like the GPU Operator job in the other blueprints, the vGPU license reference
  (`${propgroup.paif_dl_vgpu_ai_workshop_9w4np.vgpu_license}`) is tied to a specific
  namespace/workshop binding and may need correcting per deployment.

## Deploy Model Endpoint

`Deploy-Model-Endpoint.yaml` is unrelated to the Run:ai blueprints (now in `asa-ai-factory/blueprints/`) and the Nemotron-OCR blueprint above — it
provisions no VM or Kubernetes cluster. It creates a single `pais.vmware.com/v1alpha1
ModelEndpoint` custom resource (via `CCI.Supervisor.Resource`) in an **existing** Supervisor
namespace, which PAIS Model Runtime turns into a running vLLM or llama.cpp inference server
exposed through its OpenAI-compatible API.

### What it deploys

The model picked in the `modelName` input drives everything else via
`variable.modelToClassMap`, keyed by model:

| Model (`modelName` value) | GPU profile (`vmClass`) | Engine | Notes |
|---|---|---|---|
| `llama-3.2-3b-instruct` | `gpu-a100-small-8c` | vLLM | fp8 KV cache, `llama3_json` tool-call parser, auto tool choice |
| `llama-3.1-8b-instruct` | `gpu-a100-small-8c` | vLLM | AWQ int4 quantization (`--quantization=awq --dtype=half`), 6144 max context |
| `qwen2.5-coder-1.5b` | `gpu-a100-small-8c` | vLLM | 8192 max context |
| `llama-3.2-1b-instruct-gguf` | `best-effort-large` | llama.cpp | CPU-only; only `--metrics` is passed |

For each model, `modelToClassMap` supplies `modelStore` (the Harbor OCI path the model is
pulled from), `engineImage` (vLLM image tag — not set for the llama.cpp entry, see
[Known issues](#known-issues-to-verify) below), `vmClass`, and the `cliArgs` passed to the
inference server. `engine` is actually derived at deploy time from whichever `vmClass` is in
effect (`contains(vmClass, "gpu") ? "vLLM" : "LlamaCPP"`), not from a dedicated field, so
swapping in a non-GPU override (see below) also flips the engine.

### Inputs

| Input | Purpose |
|---|---|
| `modelName` | Which model to deploy. Each `oneOf` title shows the GPU profile that model will use, so the recommendation is visible before deploying. |
| `overrideGpuProfile` | Checkbox. When checked, `gpuProfileOverride` is used instead of the model's recommended `vmClass`. |
| `gpuProfileOverride` | GPU profile to use instead of the default, when `overrideGpuProfile` is checked. Always visible on the form; ignored unless the checkbox is on. Options are environment-specific VM classes (`gpu-a100-small-8c`, `gpu-h100-small-11c`, `best-effort-large`) — see [Before you deploy, item 3](#before-you-deploy-required). |
| `routingName` | The route name clients call the model at (`spec.routingName`). No default — must be supplied. |

Overriding the GPU profile does **not** adjust `cliArgs` or `engineImage` — those stay tied to
the selected model. Picking a GPU profile that's a poor fit for the model (too little VRAM, or
overriding a GPU model to `best-effort-large` and flipping the engine to llama.cpp while vLLM
`cliArgs` are still being passed) is a real possibility with this input combination.

### Outputs

`__deploymentOverview` prints a sample `curl` against the OpenAI-compatible Completions
endpoint once deployed.

### Known issues to verify

Found while reviewing this blueprint — not yet fixed, since they touch deploy-time expression
behavior that's hard to verify without a live VCF Automation environment:

- **Undefined `engineImage` for the CPU model**: `inferenceServerCustomization.engineImage`
  unconditionally reads `variable.modelToClassMap[input.modelName].engineImage`, but the
  `llama-3.2-1b-instruct-gguf` entry has no `engineImage` key. Selecting that model will resolve
  this to an image path built from an undefined value.
- **Sample curl uses the wrong field**: the `__deploymentOverview` sample request builds
  `"model"` from `input.modelName`, but the endpoint actually routes on `input.routingName`
  (`spec.routingName`). If a custom routing name is supplied, the printed sample command won't
  match the deployed endpoint.
- **`qwen2.5-coder-1.5b`'s `modelStore`** points at
  `model-store/meta-llama/llama-3.2-3b-instruct:v1` — the same path as the Llama entry. This
  looks like a copy/paste leftover rather than an actual Qwen model artifact; worth confirming
  against what's really in Harbor before relying on the Qwen option.
