#!/usr/bin/env bash
# Shared helpers for infra/new-tenant.sh and infra/restore-tenant.sh.
# Source this file; do not run it.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TENANTS_DIR="${TENANTS_DIR:-$REPO_ROOT/../nixpapier-tenants}"

die()  { echo "error: $*" >&2; exit 1; }
info() { echo "==> $*"; }

# need TOOL...  -> abort if any tool is missing
need() {
  local c missing=()
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || missing+=("$c")
  done
  [ "${#missing[@]}" -eq 0 ] || die "missing tools: ${missing[*]}"
}

# DNS-label-safe tenant names: lowercase letters, digits, hyphens
valid_name() { [[ "$1" =~ ^[a-z0-9]([-a-z0-9]{0,40}[a-z0-9])?$ ]]; }

# Reads <tenants repo>/environments/hetzner.env (see infra/hetzner.env.example)
load_config() {
  local f="$TENANTS_DIR/environments/hetzner.env"
  [ -f "$f" ] || die "config not found: $f (copy infra/hetzner.env.example there and edit it)"
  # shellcheck disable=SC1090
  . "$f"
  : "${STORAGEBOX_HOST:?set STORAGEBOX_HOST in $f}"
  : "${STORAGEBOX_USER:?set STORAGEBOX_USER in $f}"
  : "${STORAGEBOX_KEY:?set STORAGEBOX_KEY in $f}"
  STORAGEBOX_PORT="${STORAGEBOX_PORT:-23}"
  [ -r "$STORAGEBOX_KEY" ] || die "cannot read the Storage Box key: $STORAGEBOX_KEY"

  # Always target the Hetzner cluster, whatever the calling shell has set.
  export KUBECONFIG="${HETZNER_KUBECONFIG:-$HOME/.kube/nixppr-1.yaml}"

  ENV_FILE="$TENANTS_DIR/environments/hetzner.yaml"
  [ -f "$ENV_FILE" ] || die "environment file not found: $ENV_FILE"
}

# Abort unless kubectl reaches the Hetzner cluster (tunnel up, right node).
check_cluster() {
  local nodes
  nodes="$(kubectl get nodes -o name 2>/dev/null)" \
    || die "cannot reach the Hetzner cluster (is the tunnel up? run infra/kubeconfig.sh)"
  grep -q "${HETZNER_NODE:-nixppr-1}" <<<"$nodes" \
    || die "this does not look like the Hetzner cluster (no node ${HETZNER_NODE:-nixppr-1})"
}

# Abort unless the Bitwarden vault is unlocked in this shell.
bw_ready() {
  [ -n "${BW_SESSION:-}" ] \
    || die "Bitwarden is locked. bash: export BW_SESSION=\$(bw unlock --raw)   fish: set -x BW_SESSION (bw unlock --raw)"
  [ "$(bw status | jq -r .status)" = "unlocked" ] || die "Bitwarden vault is not unlocked"
  bw sync >/dev/null
}

# bw_field ITEM_JSON FIELD_NAME -> value of a custom field (empty if absent)
bw_field() {
  jq -r --arg n "$2" '[.fields[]? | select(.name == $n) | .value][0] // empty' <<<"$1"
}

# Private temp dir, removed automatically when the script exits.
make_tmp() {
  umask 077
  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
}
