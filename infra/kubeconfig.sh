#!/usr/bin/env bash
# Fetch the kubeconfig of an environment's server and (re)start its SSH tunnel.
# Usage: kubeconfig.sh [ENVIRONMENT]   (default: hetzner)
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
if [ $# -gt 0 ]; then ENVIRONMENT="$1"; fi
load_env

HOST="$SSH_HOST"
PORT="$TUNNEL_PORT"
OUT="$KUBECONFIG_FILE"
mkdir -p "$(dirname "$OUT")"

# forget the old host key (a rebuilt server has a new one)
IP="$(ssh -G "$HOST" | awk '/^hostname /{print $2}')"
ssh-keygen -R "$IP" >/dev/null 2>&1 || true

# wait for sshd to come up (up to about 5 minutes)
for _ in $(seq 1 60); do
  if ssh -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new "$HOST" true 2>/dev/null; then break; fi
  sleep 5
done

# wait for cloud-init (including the k3s install) to finish
ssh -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new "$HOST" '
  timeout 600 cloud-init status --wait >/dev/null || true
  for _ in $(seq 1 60); do sudo test -s /etc/rancher/k3s/k3s.yaml && exit 0; sleep 5; done
  echo "k3s did not come up" >&2; exit 1'

# fetch the kubeconfig and point it at the tunnel port
ssh -o ConnectTimeout=10 "$HOST" 'sudo cat /etc/rancher/k3s/k3s.yaml' \
  | sed -e "s#https://127.0.0.1:6443#https://127.0.0.1:${PORT}#" -e "s/: default/: $NODE_NAME/" > "$OUT"
chmod 600 "$OUT"

# restart the tunnel in the background
pkill -f "L ${PORT}:127.0.0.1:6443" || true
ssh -f -N -o ExitOnForwardFailure=yes -L "${PORT}:127.0.0.1:6443" "$HOST"

echo "Done ($ENVIRONMENT). In your shell run:  set -x KUBECONFIG $OUT"
