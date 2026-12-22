#!/usr/bin/env bash
# Edits the catalog in ConfigMap agw-catalog, then re-applies it with apply-catalog.sh.
#   catalog-edit.sh upsert-model '<json object for one model>'
#   catalog-edit.sh remove-model <name>
#   catalog-edit.sh set-fallback <name>
#   catalog-edit.sh patch-model <name> '<json with the fields to change>'
#   catalog-edit.sh upsert-mcp '<json target: name, host, port, path, protocol>'
#   catalog-edit.sh remove-mcp <name>
#   catalog-edit.sh set-mcp-tools '<json array of tool names>' 
# Run with KUBECONFIG pointing at the VKS cluster. NOTE: no dollar-brace sequences here.
set -euo pipefail
NS="$(printenv AGW_NAMESPACE || echo vmware-vks-agentgateway-system)"
DIR="$(cd "$(dirname "$0")" && pwd)"
# Refuse to start from nothing: applying a catalog that lacks the existing models would
# overwrite the runai-models route and drop them. Seed agw-catalog first (blueprints/README.md).
CUR="$(kubectl -n "$NS" get configmap agw-catalog -o jsonpath='{.data.catalog\.json}' 2>/dev/null || true)"
[ -n "$CUR" ] || { echo "Failure: ConfigMap agw-catalog not found in $NS; seed it with the models that already exist first"; exit 1; }

case "$1" in
  upsert-model)
    NEW=$(printf '%s' "$CUR" | jq --argjson m "$2" '
      .models = ((.models // []) | map(select(.name != $m.name)) + [$m])
      | if (.fallback // "") == "" then .fallback = $m.name else . end') ;;
  remove-model)
    NEW=$(printf '%s' "$CUR" | jq --arg n "$2" '
      .models = ((.models // []) | map(select(.name != $n)))
      | if .fallback == $n then .fallback = (.models[0].name // "") else . end') ;;
  set-fallback)
    NEW=$(printf '%s' "$CUR" | jq --arg n "$2" '
      if ((.models // []) | map(.name) | index($n)) then .fallback = $n else error("unknown model " + $n) end') ;;
  patch-model)
    NEW=$(printf '%s' "$CUR" | jq --arg n "$2" --argjson p "$3" '
      if ((.models // []) | map(.name) | index($n)) then .models |= map(if .name == $n then . + $p else . end)
      else error("unknown model " + $n) end') ;;
  upsert-mcp)
    NEW=$(printf '%s' "$CUR" | jq --argjson t "$2" '.mcpTargets = ((.mcpTargets // []) | map(select(.name != $t.name)) + [$t])') ;;
  remove-mcp)
    NEW=$(printf '%s' "$CUR" | jq --arg n "$2" '.mcpTargets = ((.mcpTargets // []) | map(select(.name != $n)))') ;;
  set-mcp-tools)
    NEW=$(printf '%s' "$CUR" | jq --argjson t "$2" '.mcpTools = $t') ;;
  *) echo "Failure: unknown action $1"; exit 1 ;;
esac

kubectl -n "$NS" create configmap agw-catalog --from-literal=catalog.json="$NEW" --dry-run=client -o yaml | kubectl apply -f -
bash "$DIR/apply-catalog.sh"
