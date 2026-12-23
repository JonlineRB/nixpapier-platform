#!/usr/bin/env bash
# Offboard a tenant: remove it from the Hetzner cluster and clean up around it.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage() {
  cat <<'EOF'
Usage: delete-tenant.sh NAME [--keep-backups] [--env ENVIRONMENT]

Removes tenant NAME from ENVIRONMENT:
  1. the helm release and the namespace (this also deletes its volumes and data)
  2. the healthchecks.io checks (paused instead with --keep-backups)
  3. the Storage Box folder with all its backups (kept with --keep-backups)
  4. the Bitwarden item nixpapier/NAME, moved to the trash (kept with --keep-backups)
  5. customers/NAME.yaml in the tenants repo

It lists everything and asks you to type the tenant name before deleting anything.
Tenants listed in PROTECTED_TENANTS (hetzner.env) are refused.
If the customer wants their data, export it first with document_exporter.

Needs: BW_SESSION set (Bitwarden unlocked) and the Hetzner tunnel up.
EOF
}

NAME="" KEEP=0 ENV_ARG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --keep-backups) KEEP=1; shift ;;
    --env)   ENV_ARG="${2:?--env needs a value}"; shift 2 ;;
    --env=*) ENV_ARG="${1#--env=}"; shift ;;
    -h|--help)      usage; exit 0 ;;
    -*)             die "unknown option: $1" ;;
    *)              [ -z "$NAME" ] || die "unexpected argument: $1"; NAME="$1"; shift ;;
  esac
done
[ -n "$NAME" ] || { usage; exit 1; }
valid_name "$NAME" || die "invalid tenant name: $NAME"
if [ -n "$ENV_ARG" ]; then
  ENVIRONMENT="$ENV_ARG"
else
  resolve_environment "$NAME"
fi

need bw jq kubectl helm curl
load_config
case " ${PROTECTED_TENANTS:-} " in
  *" $NAME "*) die "$NAME is protected (PROTECTED_TENANTS in hetzner.env)" ;;
esac
check_cluster
bw_ready
make_tmp

ITEM="nixpapier/$NAME"
CUSTOMER_FILE="$TENANTS_DIR/customers/$NAME.yaml"
item_json="$(bw get item "$ITEM" 2>/dev/null || true)"
ITEM_ID="" HC_BACKUP="" HC_RESTORE=""
if [ -n "$item_json" ]; then
  ITEM_ID="$(jq -r .id <<<"$item_json")"
  HC_BACKUP="$(bw_field "$item_json" healthcheck-uuid)"
  HC_RESTORE="$(bw_field "$item_json" healthcheck-restore-uuid)"
fi
HAVE_NS=0
if kubectl get namespace "$NAME" >/dev/null 2>&1; then HAVE_NS=1; fi

# ---- show the plan ------------------------------------------------------------
echo "About to delete tenant: $NAME"
if [ "$HAVE_NS" -eq 1 ]; then
  echo "  cluster:       helm release and namespace $NAME, with these volumes:"
  kubectl get pvc -n "$NAME" --no-headers 2>/dev/null | awk '{print "                   " $1 " (" $4 ")"}'
else
  echo "  cluster:       no namespace $NAME found (skipping)"
fi
if [ "$KEEP" -eq 1 ]; then
  echo "  healthchecks:  pause (kept)"
  echo "  Storage Box:   KEEP folder $NAME"
  echo "  Bitwarden:     KEEP $ITEM"
else
  echo "  healthchecks:  delete"
  echo "  Storage Box:   DELETE folder $NAME with all backups (irreversible)"
  echo "  Bitwarden:     move $ITEM to the trash"
fi
echo "  tenants repo:  remove $CUSTOMER_FILE"
echo
read -r -p "Type the tenant name to confirm: " ANSWER
[ "$ANSWER" = "$NAME" ] || die "confirmation did not match, nothing was deleted"

# ---- 1. cluster ----------------------------------------------------------------
if helm status "$NAME" -n "$NAME" >/dev/null 2>&1; then
  info "uninstalling helm release $NAME"
  helm uninstall "$NAME" -n "$NAME"
fi
if [ "$HAVE_NS" -eq 1 ]; then
  info "deleting namespace $NAME (this removes the PVCs and their volumes)"
  kubectl delete namespace "$NAME" --wait=true --timeout=5m
fi

# ---- 2. healthchecks -----------------------------------------------------------
if [ -n "$HC_BACKUP$HC_RESTORE" ]; then
  if [ -z "${HC_API_KEY:-}" ]; then
    hc_item="$(bw get item "nixpapier/healthchecks-api" 2>/dev/null || true)"
    HC_API_KEY="$(bw_field "$hc_item" api-key)"
  fi
  if [ -z "${HC_API_KEY:-}" ]; then
    echo "warning: no healthchecks.io API key found, delete the checks by hand" >&2
  else
    printf 'X-Api-Key: %s' "$HC_API_KEY" > "$TMP/hc-header"
    for uuid in "$HC_BACKUP" "$HC_RESTORE"; do
      [ -n "$uuid" ] || continue
      if [ "$KEEP" -eq 1 ]; then
        info "pausing check $uuid"
        curl -fsS -X POST "https://healthchecks.io/api/v3/checks/$uuid/pause" -H @"$TMP/hc-header" >/dev/null \
          || echo "warning: could not pause check $uuid" >&2
      else
        info "deleting check $uuid"
        curl -fsS -X DELETE "https://healthchecks.io/api/v3/checks/$uuid" -H @"$TMP/hc-header" >/dev/null \
          || echo "warning: could not delete check $uuid (already gone?)" >&2
      fi
    done
  fi
fi

# ---- 3. Storage Box folder -------------------------------------------------------
if [ "$KEEP" -eq 0 ]; then
  info "deleting Storage Box folder $NAME"
  if command -v rclone >/dev/null 2>&1; then
    rclone purge ":sftp,host=$STORAGEBOX_HOST,user=$STORAGEBOX_USER,port=$STORAGEBOX_PORT,key_file=$STORAGEBOX_KEY:$NAME" \
      || echo "warning: rclone purge failed, or the folder was already gone" >&2
  elif command -v rsync >/dev/null 2>&1; then
    mkdir -p "$TMP/empty"
    SSH_OPTS="ssh -p $STORAGEBOX_PORT -i $STORAGEBOX_KEY -o StrictHostKeyChecking=accept-new"
    if rsync -a --delete -e "$SSH_OPTS" "$TMP/empty/" "$STORAGEBOX_USER@$STORAGEBOX_HOST:$NAME/"; then
      $SSH_OPTS "$STORAGEBOX_USER@$STORAGEBOX_HOST" rmdir "$NAME" \
        || echo "warning: the folder $NAME is empty but could not be removed" >&2
    else
      echo "warning: could not empty the folder $NAME" >&2
    fi
  else
    echo "warning: install rclone or rsync to delete the Storage Box folder $NAME" >&2
  fi
fi

# ---- 4. Bitwarden -------------------------------------------------------------
if [ "$KEEP" -eq 0 ] && [ -n "$ITEM_ID" ]; then
  info "moving $ITEM to the Bitwarden trash"
  bw delete item "$ITEM_ID" >/dev/null
fi

# ---- 5. tenant file --------------------------------------------------------------
if [ -e "$CUSTOMER_FILE" ]; then
  info "removing $CUSTOMER_FILE"
  if git -C "$TENANTS_DIR" ls-files --error-unmatch "customers/$NAME.yaml" >/dev/null 2>&1; then
    git -C "$TENANTS_DIR" rm -q "customers/$NAME.yaml"
  else
    rm "$CUSTOMER_FILE"
  fi
fi

if [ -n "${TENANT_DNS_IP:-}" ]; then
  echo "Remember to delete the DNS record: $NAME.$(awk '/^baseDomain:/ {print $2}' "$ENV_FILE")  A  $TENANT_DNS_IP" >&2
fi
cat <<EOF

Tenant $NAME is removed. Remaining checks:
  hcloud volume list                 (its volumes should be gone within a minute)
  cd $TENANTS_DIR && git commit -m "Remove tenant $NAME"
EOF
