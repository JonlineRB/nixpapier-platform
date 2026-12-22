#!/usr/bin/env bash
# Build (if a create-server script exists) and bootstrap an environment.
# Usage: up.sh [ENVIRONMENT]   (default: hetzner)
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
ENVIRONMENT="${1:-hetzner}"
export ENVIRONMENT

if [ -x "./$ENVIRONMENT/create-server.sh" ]; then
  "./$ENVIRONMENT/create-server.sh"
else
  echo "no ./$ENVIRONMENT/create-server.sh, assuming the server already exists"
fi
./kubeconfig.sh "$ENVIRONMENT"
./bootstrap.sh "$ENVIRONMENT"
