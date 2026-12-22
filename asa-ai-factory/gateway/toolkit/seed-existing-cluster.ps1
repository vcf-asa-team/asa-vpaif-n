<#
Prepares a gateway that was installed BY HAND (not by the Run:ai blueprint) for the AI-Gateway-*
day-2 blueprints: creates ConfigMap agw-toolkit (the scripts) and agw-catalog (the models the
gateway already serves). Run it from this folder (asa-ai-factory\gateway\toolkit):

  .\seed-existing-cluster.ps1 -Kubeconfig ..\..\..\..\runai-asa-kubeconfig.yaml
  .\seed-existing-cluster.ps1 -CatalogFile .\my-catalog.json     # your own model list

IMPORTANT: the catalog must list EVERY model the gateway serves today. The day-2 blueprints
re-render the runai-models route from the catalog, so a model missing here would be dropped
from the route. The default catalog.example.json holds llama-3-1b and llama-3-3b with the
limits from resources/models.yaml (checked to render the same resources).
Does not change any gateway resource itself: the next day-2 run applies the catalog.
#>
param(
  [string]$Kubeconfig = ".\runai-asa-kubeconfig.yaml",
  [string]$Namespace = "vmware-vks-agentgateway-system",
  [string]$CatalogFile = ".\catalog.example.json"
)
$ErrorActionPreference = "Stop"
$k = @("--kubeconfig", $Kubeconfig)

kubectl create configmap agw-toolkit -n $Namespace `
  --from-file=render-catalog.sh --from-file=apply-catalog.sh --from-file=catalog-edit.sh `
  --dry-run=client -o yaml @k | kubectl apply -f - @k
kubectl create configmap agw-catalog -n $Namespace `
  --from-file=catalog.json=$CatalogFile --dry-run=client -o yaml @k | kubectl apply -f - @k
Write-Host "Done. Check: kubectl get configmap agw-toolkit agw-catalog -n $Namespace"
