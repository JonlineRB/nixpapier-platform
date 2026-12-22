#!/usr/bin/env bash
# Restore a tenant on the Hetzner cluster from its Storage Box backup.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage() {
  cat <<'EOF'
Usage:
  restore-tenant.sh NAME [--as TARGET] [--prod-cert]
  restore-tenant.sh NAME --finalize

Restore mode (default):
  Reads NAME's secrets from the Bitwarden item "nixpapier/NAME", creates the
  namespace and the Secret, and installs the chart with restore.fromBackup=true,
  backups switched off and the Let's Encrypt STAGING certificate.
    --as TARGET    restore into a different name (e.g. a scratch copy)
    --prod-cert    use the production certificate instead of staging

Finalize mode:
  After you have verified a restore of NAME itself, switches it to normal
  operation: restore off, backups on, production certificate.

Needs: BW_SESSION set (Bitwarden unlocked) and the Hetzner tunnel up.
EOF
}

NAME="" TARGET="" FINALIZE=0 ISSUER="letsencrypt-staging"
while [ $# -gt 0 ]; do
  case "$1" in
    --as)        TARGET="${2:?--as needs a name}"; shift 2 ;;
    --prod-cert) ISSUER="letsencrypt-prod"; shift ;;
    --finalize)  FINALIZE=1; shift ;;
    -h|--help)   usage; exit 0 ;;
    -*)          die "unknown option: $1" ;;
    *)           [ -z "$NAME" ] || die "unexpected argument: $1"; NAME="$1"; shift ;;
  esac
done
[ -n "$NAME" ] || { usage; exit 1; }
TARGET="${TARGET:-$NAME}"
valid_name "$NAME"   || die "invalid tenant name: $NAME"
valid_name "$TARGET" || die "invalid target name: $TARGET"
resolve_environment "$NAME"

need kubectl helm
load_config
check_cluster

CUSTOMER_FILE="$TENANTS_DIR/customers/$NAME.yaml"
[ -f "$CUSTOMER_FILE" ] || die "tenant file not found: $CUSTOMER_FILE"
BASE_DOMAIN="$(awk '/^baseDomain:/ {print $2}' "$ENV_FILE")"

# ---- finalize: go live after a verified restore ------------------------------
if [ "$FINALIZE" -eq 1 ]; then
  [ "$TARGET" = "$NAME" ] || die "--finalize cannot be combined with --as"
  kubectl get namespace "$NAME" >/dev/null 2>&1 || die "namespace $NAME does not exist"
  info "switching $NAME to normal operation (restore off, backups on, production certificate)"
  helm upgrade "$NAME" "$REPO_ROOT/chart" -n "$NAME" -f "$ENV_FILE" -f "$CUSTOMER_FILE"
  info "requesting a fresh certificate"
  kubectl delete certificate,secret "$NAME-tls" -n "$NAME" --ignore-not-found
  echo
  echo "Watch the certificate:  kubectl get certificate -n $NAME -w"
  exit 0
fi

# ---- restore -----------------------------------------------------------------
need bw jq
bw_ready

ITEM="nixpapier/$NAME"
item_json="$(bw get item "$ITEM" 2>/dev/null)" || die "Bitwarden item not found: $ITEM"
RESTIC_PW="$(bw_field "$item_json" restic-password)"
HC_BACKUP="$(bw_field "$item_json" healthcheck-uuid)"
HC_RESTORE="$(bw_field "$item_json" healthcheck-restore-uuid)"
[ -n "$RESTIC_PW" ]  || die "field restic-password is missing in $ITEM"
[ -n "$HC_BACKUP" ]  || die "field healthcheck-uuid is missing in $ITEM"
[ -n "$HC_RESTORE" ] || die "field healthcheck-restore-uuid is missing in $ITEM"

# The dangerous case is restoring over a live tenant, so refuse outright.
if kubectl get namespace "$TARGET" >/dev/null 2>&1; then
  die "namespace $TARGET already exists; refusing to restore over it"
fi

make_tmp
printf '%s' "$RESTIC_PW"  > "$TMP/password"
printf '%s' "$HC_BACKUP"  > "$TMP/healthcheck-uuid"
printf '%s' "$HC_RESTORE" > "$TMP/healthcheck-restore-uuid"
unset RESTIC_PW HC_BACKUP HC_RESTORE item_json

info "creating namespace and credentials for $TARGET"
kubectl create namespace "$TARGET"
kubectl create secret generic "$TARGET-restic-creds" -n "$TARGET" \
  --from-file=password="$TMP/password" \
  --from-file=ssh-key="$STORAGEBOX_KEY" \
  --from-file=healthcheck-uuid="$TMP/healthcheck-uuid" \
  --from-file=healthcheck-restore-uuid="$TMP/healthcheck-restore-uuid"

EXTRA=()
if [ "$TARGET" = "$NAME" ]; then
  SUBDOMAIN="$(awk '/^subdomain:/ {print $2}' "$CUSTOMER_FILE")"
else
  SUBDOMAIN="$TARGET"
  EXTRA+=(--set "subdomain=$TARGET")
fi

wait_for_dns "$SUBDOMAIN.$BASE_DOMAIN"
info "installing $TARGET from the latest backup of $NAME ($ISSUER certificate)"
if ! helm install "$TARGET" "$REPO_ROOT/chart" -n "$TARGET" \
      -f "$ENV_FILE" -f "$CUSTOMER_FILE" \
      --set restore.fromBackup=true \
      --set backup.enabled=false \
      --set "tls.clusterIssuer=$ISSUER" \
      ${EXTRA[@]+"${EXTRA[@]}"}; then
  echo "helm install failed. To retry from scratch: kubectl delete namespace $TARGET" >&2
  exit 1
fi

cat <<EOF

Restore started. Next:
  kubectl get pods -n $TARGET -w
  kubectl logs -n $TARGET $TARGET-postgres-0 -c restore-postgres
  kubectl logs -n $TARGET deploy/$TARGET-paperless -c restore-media
  kubectl exec -n $TARGET $TARGET-postgres-0 -c postgres -- psql -U paperless -d paperless -tAc "select count(*) from documents_document;"
  https://$SUBDOMAIN.$BASE_DOMAIN   (log in with the SOURCE tenant's admin password)

When satisfied:
  scratch copy (--as):  helm uninstall $TARGET -n $TARGET && kubectl delete namespace $TARGET
  real recovery:        infra/restore-tenant.sh $NAME --finalize
EOF
