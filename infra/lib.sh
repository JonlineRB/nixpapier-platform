#!/usr/bin/env bash
# Shared helpers for the infra scripts. Source this file; do not run it.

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

# tenant_environment NAME -> the environment recorded in customers/NAME.yaml
# (top-level key "environment:"), or "hetzner" when the file or the key is missing.
tenant_environment() {
  local f="$TENANTS_DIR/customers/$1.yaml" recorded=""
  if [ -f "$f" ]; then recorded="$(awk '/^environment:/ {print $2; exit}' "$f")"; fi
  echo "${recorded:-hetzner}"
}

# resolve_environment NAME -> sets ENVIRONMENT for an existing tenant. An explicit
# ENVIRONMENT must agree with what the tenant file records.
resolve_environment() {
  local recorded
  recorded="$(tenant_environment "$1")"
  if [ -z "${ENVIRONMENT:-}" ]; then
    ENVIRONMENT="$recorded"
  elif [ -f "$TENANTS_DIR/customers/$1.yaml" ] && [ "$ENVIRONMENT" != "$recorded" ]; then
    die "tenant $1 is recorded in environment '$recorded', but ENVIRONMENT is '$ENVIRONMENT'"
  fi
  export ENVIRONMENT
}

# Loads environments/common.env and environments/$ENVIRONMENT.env (node, tunnel, ...).
# Needs no Storage Box settings, so kubeconfig.sh and bootstrap.sh can use it too.
load_env() {
  ENVIRONMENT="${ENVIRONMENT:-hetzner}"
  export ENVIRONMENT
  local d="$TENANTS_DIR/environments"
  if [ -f "$d/common.env" ]; then
    # shellcheck disable=SC1091
    . "$d/common.env"
  fi
  [ -f "$d/$ENVIRONMENT.env" ] || die "environment file not found: $d/$ENVIRONMENT.env"
  # shellcheck disable=SC1090
  . "$d/$ENVIRONMENT.env"
  : "${NODE_NAME:?set NODE_NAME in $d/$ENVIRONMENT.env}"
  : "${TUNNEL_PORT:?set TUNNEL_PORT in $d/$ENVIRONMENT.env}"
  SSH_HOST="${SSH_HOST:-$NODE_NAME}"
  KUBECONFIG_FILE="${KUBECONFIG_FILE:-$HOME/.kube/$NODE_NAME.yaml}"
  # Always target this environment's cluster, whatever the calling shell has set.
  export KUBECONFIG="$KUBECONFIG_FILE"
  ENV_FILE="$d/$ENVIRONMENT.yaml"
  [ -f "$ENV_FILE" ] || die "environment values file not found: $ENV_FILE"
}

# load_env plus the Storage Box settings the tenant scripts need.
load_config() {
  load_env
  : "${STORAGEBOX_HOST:?set STORAGEBOX_HOST in common.env}"
  : "${STORAGEBOX_USER:?set STORAGEBOX_USER in common.env}"
  : "${STORAGEBOX_KEY:?set STORAGEBOX_KEY in common.env}"
  STORAGEBOX_PORT="${STORAGEBOX_PORT:-23}"
  [ -r "$STORAGEBOX_KEY" ] || die "cannot read the Storage Box key: $STORAGEBOX_KEY"
}

# Abort unless kubectl reaches this environment's cluster (tunnel up, right node).
check_cluster() {
  local nodes
  nodes="$(kubectl get nodes -o name 2>/dev/null)" \
    || die "cannot reach the $ENVIRONMENT cluster (is the tunnel up? run infra/kubeconfig.sh $ENVIRONMENT)"
  grep -q "$NODE_NAME" <<<"$nodes" \
    || die "this does not look like the $ENVIRONMENT cluster (no node $NODE_NAME)"
}

# wait_for_dns FQDN -> only when TENANT_DNS_IP is set for this environment: wait until
# the name resolves to it (you create the A record by hand in the Hetzner DNS console).
wait_for_dns() {
  [ -n "${TENANT_DNS_IP:-}" ] || return 0
  need dig
  info "create this DNS record now:  $1  A  $TENANT_DNS_IP  (TTL 300)"
  local _
  for _ in $(seq 1 90); do
    if [ "$(dig +short "$1" @1.1.1.1 | head -1)" = "$TENANT_DNS_IP" ]; then return 0; fi
    sleep 10
  done
  die "$1 does not resolve to $TENANT_DNS_IP yet; create the record, then rerun this script"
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
