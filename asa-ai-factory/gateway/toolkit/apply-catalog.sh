#!/usr/bin/env bash
# Applies the catalog stored in ConfigMap agw-catalog (key catalog.json) to the cluster:
# renders it (render-catalog.sh, same directory), applies the result, then deletes
# catalog-managed resources that are no longer in it (label app.kubernetes.io/managed-by=agw-catalog).
# Run with KUBECONFIG pointing at the VKS cluster. NOTE: no dollar-brace sequences here.
set -euo pipefail
NS="$(printenv AGW_NAMESPACE || echo vmware-vks-agentgateway-system)"
DIR="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d)"

kubectl -n "$NS" get configmap agw-catalog -o jsonpath='{.data.catalog\.json}' > "$WORK/catalog.json"
bash "$DIR/render-catalog.sh" "$WORK/catalog.json" > "$WORK/rendered.json"

# kagent reaches /mcp with the kagent gateway key; kagent wants the full header value in a Secret
if [ "$(jq -r '.kagent // false' "$WORK/catalog.json")" = "true" ] && kubectl get namespace kagent >/dev/null 2>&1; then
  KKEY="$(kubectl -n "$NS" get secret runai-api-keys -o jsonpath='{.data.kagent}' 2>/dev/null | base64 -d || true)"
  if [ -n "$KKEY" ]; then
    kubectl -n kagent create secret generic runai-gateway-auth --from-literal=Authorization="Bearer $KKEY" \
      --dry-run=client -o yaml | kubectl apply -f -
  else
    echo "Status: no kagent entry in runai-api-keys; kagent will not be able to call /mcp"
  fi
fi

COUNT=$(jq '.items | length' "$WORK/rendered.json")
if [ "$COUNT" -gt 0 ]; then
  kubectl apply -f "$WORK/rendered.json"
fi

# prune: anything managed by the catalog that is not in the rendered set
jq -r '.items[] | (.kind | ascii_downcase) + "/" + .metadata.name' "$WORK/rendered.json" | sort > "$WORK/want.txt"
for res in agentgatewaybackends.agentgateway.dev agentgatewaypolicies.agentgateway.dev httproutes.gateway.networking.k8s.io; do
  kubectl -n "$NS" get "$res" -l app.kubernetes.io/managed-by=agw-catalog -o name 2>/dev/null \
    | sed -E 's#^([a-z]+)\.[^/]*/#\1/#' | sort > "$WORK/have.txt" || true
  comm -13 "$WORK/want.txt" "$WORK/have.txt" | while read -r gone; do
    [ -z "$gone" ] && continue
    echo "Status: Removing $gone (no longer in the catalog)"
    kubectl -n "$NS" delete "$gone" --ignore-not-found
  done
done
# kagent ModelConfigs and the RemoteMCPServer live in the kagent namespace
if [ "$(jq -r '.kagent // false' "$WORK/catalog.json")" = "true" ]; then
  for kres in modelconfigs.kagent.dev remotemcpservers.kagent.dev; do
    kubectl -n kagent get "$kres" -l app.kubernetes.io/managed-by=agw-catalog -o name 2>/dev/null \
      | sed -E 's#^([a-z]+)\.[^/]*/#\1/#' | sort > "$WORK/have.txt" || true
    comm -13 "$WORK/want.txt" "$WORK/have.txt" | while read -r gone; do
      [ -z "$gone" ] && continue
      echo "Status: Removing $gone (no longer in the catalog)"
      kubectl -n kagent delete "$gone" --ignore-not-found
    done
  done
fi
rm -rf "$WORK"
echo "Status: catalog applied ($COUNT resources)"
