#!/usr/bin/env bash
# Generate random API keys and create/update the runai-api-keys Secret that the
# runai-api-keys policy (resources/security.yaml) reads. Run against the VKS guest cluster.
#
#   ./create-api-keys.sh                          # keys for open-webui and team-a
#   ./create-api-keys.sh open-webui alice bob     # your own key names
#   KUBECONFIG=./runai-asa-kubeconfig.yaml ./create-api-keys.sh
#   PRINT_ONLY=1 ./create-api-keys.sh             # just print keys, touch nothing
#   NAMESPACE=... SECRET_NAME=... to override the defaults
#
# Re-running REPLACES every key in the Secret. The keys are printed once; nothing is
# written to disk. Clients send:  Authorization: Bearer <key>
set -euo pipefail

NAMESPACE="${NAMESPACE:-vmware-vks-agentgateway-system}"
SECRET_NAME="${SECRET_NAME:-runai-api-keys}"
names=("$@")
[ ${#names[@]} -eq 0 ] && names=(open-webui team-a)

literals=()
summary=""
for n in "${names[@]}"; do
  key="sk-$(openssl rand -hex 20)"
  literals+=("--from-literal=${n}=${key}")
  summary+="$(printf '  %-12s %s' "$n" "$key")"$'\n'
done

if [ -z "${PRINT_ONLY:-}" ]; then
  kubectl create secret generic "$SECRET_NAME" -n "$NAMESPACE" "${literals[@]}" \
    --dry-run=client -o yaml | kubectl apply -f -
  echo; echo "Secret $NAMESPACE/$SECRET_NAME written."
fi

echo; echo "Keys (shown once - copy them now):"
printf '%s' "$summary"
echo; echo 'Use:  curl -H "Authorization: Bearer <key>" http://<gateway-ip>:8080/v1/chat/completions ...'
