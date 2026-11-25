#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
./create-server.sh
./fw-ssh.sh
./kubeconfig.sh
./bootstrap.sh
