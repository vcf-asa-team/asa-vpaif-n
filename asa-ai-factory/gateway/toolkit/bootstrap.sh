#!/usr/bin/env bash
# Day-1 bootstrap, run by the blueprint Job INSIDE the VKS cluster (KUBECONFIG already set)
# after the agentgateway add-on was requested on the Supervisor. Files it needs are written
# next to it (see embed-toolkit.py): render-catalog.sh, apply-catalog.sh, catalog-edit.sh and
# the yaml files. Environment: ENABLE_KAGENT (true/false), KAGENT_VERSION.
# Prints "Status:" / "Failure:" lines (the blueprint turns them into progress messages).
# DRAFT: written from the steps tested by hand; not run end to end yet.
# NOTE: no dollar-brace sequences in this file (the blueprint template engine evaluates them).
DIR="$(cd "$(dirname "$0")" && pwd)"
NS=vmware-vks-agentgateway-system
ENABLE_KAGENT="$(printenv ENABLE_KAGENT || echo true)"
KAGENT_VERSION="$(printenv KAGENT_VERSION || echo 0.10.7)"
fail() { echo "Failure: $1"; exit 1; }

echo "Status: Waiting for the agentgateway add-on CRDs"
for i in $(seq 1 120); do
  kubectl get crd agentgatewaypolicies.agentgateway.dev >/dev/null 2>&1 && break
  sleep 15
done
kubectl get crd agentgatewaypolicies.agentgateway.dev >/dev/null 2>&1 || fail "agentgateway CRDs did not appear (check the AddonInstall on the Supervisor)"
kubectl wait --for=condition=Established crd/agentgatewaypolicies.agentgateway.dev --timeout=120s || fail "CRDs not established"

echo "Status: Waiting for the agentgateway controller"
for i in $(seq 1 60); do
  kubectl get namespace $NS >/dev/null 2>&1 && kubectl -n $NS get deploy -o name 2>/dev/null | grep -q . && break
  sleep 10
done
kubectl -n $NS wait --for=condition=Available deployment --all --timeout=600s || fail "agentgateway controller not available"

echo "Status: Creating the Gateway (http 8080, https 8443)"
kubectl apply -f "$DIR/gateway.yaml" || fail "could not apply the Gateway"

echo "Status: Waiting for the Gateway LoadBalancer IP"
GW_IP=""
for i in $(seq 1 60); do
  GW_IP=$(kubectl -n $NS get svc agentgateway-proxy -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null)
  [ -n "$GW_IP" ] && break
  sleep 10
done
[ -n "$GW_IP" ] || fail "Gateway Service got no LoadBalancer IP"
echo "Status: Gateway IP is $GW_IP"

if ! kubectl -n $NS get secret agentgateway-tls >/dev/null 2>&1; then
  echo "Status: Creating a self-signed certificate for $GW_IP"
  T=$(mktemp -d)
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 365 \
    -keyout "$T/tls.key" -out "$T/tls.crt" -subj "/CN=agentgateway-proxy" \
    -addext "subjectAltName=IP:$GW_IP,DNS:agentgateway-proxy.$NS.svc.cluster.local" || fail "openssl failed"
  kubectl -n $NS create secret tls agentgateway-tls --cert="$T/tls.crt" --key="$T/tls.key" || fail "could not create the TLS secret"
  rm -rf "$T"
fi

if ! kubectl -n $NS get secret runai-api-keys >/dev/null 2>&1; then
  echo "Status: Creating API keys (entries: admin, kagent)"
  kubectl -n $NS create secret generic runai-api-keys \
    --from-literal=admin="sk-$(openssl rand -hex 20)" \
    --from-literal=kagent="sk-$(openssl rand -hex 20)" || fail "could not create the API key secret"
fi
kubectl apply -f "$DIR/security.yaml" || fail "could not apply the API key policy"

echo "Status: Installing the model catalog tools"
kubectl -n $NS create configmap agw-toolkit \
  --from-file="$DIR/render-catalog.sh" --from-file="$DIR/apply-catalog.sh" --from-file="$DIR/catalog-edit.sh" \
  --dry-run=client -o yaml | kubectl apply -f - || fail "could not store the toolkit"
if ! kubectl -n $NS get configmap agw-catalog >/dev/null 2>&1; then
  KAGENT_FLAG=false; [ "$ENABLE_KAGENT" = "true" ] && KAGENT_FLAG=true
  kubectl -n $NS create configmap agw-catalog --from-literal=catalog.json="{\"models\":[],\"kagent\":$KAGENT_FLAG}" || fail "could not create the catalog"
fi

if kubectl get crd podmonitors.monitoring.coreos.com >/dev/null 2>&1; then
  echo "Status: Adding Prometheus monitors for the gateway"
  kubectl apply -f "$DIR/monitoring.yaml" || echo "Status: monitoring.yaml failed (continuing)"
fi

if [ "$ENABLE_KAGENT" = "true" ]; then
  echo "Status: Installing kagent $KAGENT_VERSION"
  kubectl create namespace kagent --dry-run=client -o yaml | kubectl apply -f -
  kubectl label namespace kagent pod-security.kubernetes.io/enforce=baseline --overwrite
  helm upgrade -i kagent-crds oci://ghcr.io/kagent-dev/kagent/helm/kagent-crds -n kagent --version "$KAGENT_VERSION" || fail "kagent CRDs install failed"
  # helm and kubectl cache API discovery; the copy taken before the kagent CRDs existed does not know
  # kagent.dev, so the release fails with "no matches for kind Agent". Wait for the CRDs, drop the
  # discovery caches (not ~/.cache/helm: it holds repo data) and retry.
  for crd in agents modelconfigs toolservers; do
    for i in $(seq 1 60); do
      [ "$(kubectl get crd $crd.kagent.dev -o jsonpath='{.status.conditions[?(@.type=="Established")].status}' 2>/dev/null)" = "True" ] && break
      sleep 5
    done
  done
  KAGENT_OK=false
  for attempt in 1 2 3 4; do
    rm -rf "$HOME/.kube/cache" "$HOME/.kube/http-cache" /root/.kube/cache /root/.kube/http-cache 2>/dev/null
    if helm upgrade -i kagent oci://ghcr.io/kagent-dev/kagent/helm/kagent -n kagent --version "$KAGENT_VERSION" -f "$DIR/kagent-values.yaml"; then
      KAGENT_OK=true
      break
    fi
    echo "Status: kagent install attempt $attempt failed, retrying"
    helm uninstall kagent -n kagent >/dev/null 2>&1
    sleep 20
  done
  [ "$KAGENT_OK" = "true" ] || fail "kagent install failed"
  kubectl -n kagent rollout status deployment/kagent-controller --timeout=600s || fail "kagent controller not ready"

  echo "Status: Giving kagent a gateway key and exposing its A2A endpoint through the gateway"
  KAGENT_KEY=$(kubectl -n $NS get secret runai-api-keys -o jsonpath='{.data.kagent}' | base64 -d)
  kubectl -n kagent create secret generic runai-gateway-key --from-literal=OPENAI_API_KEY="$KAGENT_KEY" \
    --dry-run=client -o yaml | kubectl apply -f -
  kubectl -n $NS get secret runai-api-keys -o json \
    | jq 'del(.metadata.namespace,.metadata.uid,.metadata.resourceVersion,.metadata.creationTimestamp,.metadata.ownerReferences) | .metadata.namespace="kagent"' \
    | kubectl apply -f - || fail "could not copy the API keys to the kagent namespace"
  kubectl apply -f "$DIR/kagent-expose.yaml" || fail "could not expose kagent through the gateway"
  if kubectl get crd servicemonitors.monitoring.coreos.com >/dev/null 2>&1; then
    kubectl apply -f "$DIR/kagent-monitoring.yaml" || echo "Status: kagent-monitoring.yaml failed (continuing)"
  fi
fi

echo "Status: agentgateway is ready at http://$GW_IP:8080 (https://$GW_IP:8443)"
echo "Success: done"
