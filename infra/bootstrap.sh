#!/usr/bin/env bash
set -euo pipefail

: "${ACME_EMAIL:?set ACME_EMAIL first, e.g. in fish: set -Ux ACME_EMAIL you@example.com}"

# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
if [ $# -gt 0 ]; then ENVIRONMENT="$1"; fi
load_env

helm repo add jetstack https://charts.jetstack.io >/dev/null 2>&1 || true
helm repo update >/dev/null

helm upgrade --install cert-manager jetstack/cert-manager \
  --namespace cert-manager --create-namespace \
  --version v1.21.3 \
  --set crds.enabled=true \
  --wait --timeout 5m

# the cert-manager webhook needs a few seconds before it accepts issuers
for _ in $(seq 1 12); do
  sed "s/YOUR-EMAIL/${ACME_EMAIL}/" "$(dirname "$0")/cluster-issuers.yaml" | kubectl apply -f - && break
  sleep 5
done

if [ "${INSTALL_CSI:-0}" = 1 ]; then
  # Hetzner CSI driver (volumes for tenants); the token comes from Bitwarden
  TOKEN_FILE="$(mktemp)"; trap 'rm -f "$TOKEN_FILE"' EXIT
  bw get item nixpapier/hcloud-csi | jq -j '.fields[] | select(.name=="token") | .value' > "$TOKEN_FILE"
  kubectl -n kube-system create secret generic hcloud --from-file=token="$TOKEN_FILE" --dry-run=client -o yaml | kubectl apply -f -
  helm repo add hcloud https://charts.hetzner.cloud >/dev/null 2>&1 || true
  helm upgrade --install hcloud-csi hcloud/hcloud-csi -n kube-system --wait --timeout 5m
fi

kubectl get clusterissuer
