#!/usr/bin/env bash
# Onboard a new tenant on the Hetzner cluster.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage() {
  cat <<'EOF'
Usage: new-tenant.sh NAME ADMIN_EMAIL [--profile none|gobd] [--staging] [--no-first-backup] [--env ENV]

Creates everything a new tenant needs and installs it on the Hetzner cluster:
  1. healthchecks.io checks (NAME-backup and NAME-restore)
  2. a Bitwarden item "nixpapier/NAME" with the restic password and check UUIDs
  3. the Storage Box folder and the restic repository
  4. customers/NAME.yaml in the tenants repo
  5. the Secret NAME-restic-creds and the helm release
  6. a first backup, to prove the whole chain works

Safe to re-run after a failure: finished steps are detected and skipped.

Needs: BW_SESSION set (Bitwarden unlocked), the Hetzner tunnel up, and either
HC_API_KEY or a Bitwarden item "nixpapier/healthchecks-api" with a custom
field "api-key" (a read-write healthchecks.io API key).

Options:
  --profile P        seed profile, none or gobd (default gobd)
  --staging          use the Let's Encrypt staging certificate
  --no-first-backup  do not wait for paperless and run the first backup
  --env ENV environment, hetzner or contabo (default hetzner)
EOF
}

NAME="" EMAIL="" PROFILE="gobd" STAGING=0 FIRST_BACKUP=1
while [ $# -gt 0 ]; do
  case "$1" in
    --profile)         PROFILE="${2:?--profile needs a value}"; shift 2 ;;
    --staging)         STAGING=1; shift ;;
    --no-first-backup) FIRST_BACKUP=0; shift ;;
    -h|--help)         usage; exit 0 ;;
    --env) ENVIRONMENT="${2:?--env needs a name}"; shift 2 ;;
    -*)                die "unknown option: $1" ;;
    *)
      if   [ -z "$NAME" ];  then NAME="$1"
      elif [ -z "$EMAIL" ]; then EMAIL="$1"
      else die "unexpected argument: $1"
      fi
      shift ;;
  esac
done
[ -n "$NAME" ] && [ -n "$EMAIL" ] || { usage; exit 1; }
valid_name "$NAME" || die "invalid tenant name: $NAME (lowercase letters, digits, hyphens)"
[[ "$EMAIL" == *@*.* ]] || die "invalid email: $EMAIL"
case "$PROFILE" in none|gobd) ;; *) die "unknown seed profile: $PROFILE" ;; esac
resolve_environment "$NAME"

need bw jq kubectl helm restic ssh sftp curl openssl
load_config
check_cluster
bw_ready
make_tmp

SB="$STORAGEBOX_USER@$STORAGEBOX_HOST"
REPOSITORY="sftp:$SB:$NAME"
ITEM="nixpapier/$NAME"
CUSTOMER_FILE="$TENANTS_DIR/customers/$NAME.yaml"
BASE_DOMAIN="$(awk '/^baseDomain:/ {print $2}' "$ENV_FILE")"

if helm status "$NAME" -n "$NAME" >/dev/null 2>&1; then
  die "helm release $NAME is already installed"
fi

# ---- 1+2. healthchecks and the Bitwarden item --------------------------------
item_json="$(bw get item "$ITEM" 2>/dev/null || true)"
if [ -n "$item_json" ]; then
  info "Bitwarden item $ITEM already exists, reusing its values"
  RESTIC_PW="$(bw_field "$item_json" restic-password)"
  HC_BACKUP="$(bw_field "$item_json" healthcheck-uuid)"
  HC_RESTORE="$(bw_field "$item_json" healthcheck-restore-uuid)"
  { [ -n "$RESTIC_PW" ] && [ -n "$HC_BACKUP" ] && [ -n "$HC_RESTORE" ]; } \
    || die "Bitwarden item $ITEM is missing a field"
else
  if [ -z "${HC_API_KEY:-}" ]; then
    hc_item="$(bw get item "nixpapier/healthchecks-api" 2>/dev/null)" \
      || die "set HC_API_KEY, or create the Bitwarden item 'nixpapier/healthchecks-api' with a custom field 'api-key'"
    HC_API_KEY="$(bw_field "$hc_item" api-key)"
    [ -n "$HC_API_KEY" ] || die "field api-key is empty in nixpapier/healthchecks-api"
  fi
  printf 'X-Api-Key: %s' "$HC_API_KEY" > "$TMP/hc-header"

  # hc_create NAME TIMEOUT_SECONDS GRACE_SECONDS -> prints the check's UUID
  hc_create() {
    local resp
    resp="$(jq -n --arg name "$1" --argjson timeout "$2" --argjson grace "$3" \
        '{name: $name, tags: "nixpapier", timeout: $timeout, grace: $grace, unique: ["name"], channels: "*"}' \
      | curl -fsS -X POST https://healthchecks.io/api/v3/checks/ \
          -H @"$TMP/hc-header" -H 'Content-Type: application/json' --data-binary @-)" \
      || die "healthchecks.io API call failed for check '$1'"
    jq -r '.ping_url | split("/") | last' <<<"$resp"
  }

  info "creating healthchecks.io checks"
  HC_BACKUP="$(hc_create "$NAME-backup" 86400 7200)"        # daily, 2h grace
  HC_RESTORE="$(hc_create "$NAME-restore" 7776000 1209600)"  # 90 days, 14 days grace
  [ -n "$HC_BACKUP" ] && [ -n "$HC_RESTORE" ] || die "healthchecks.io returned no check id"

  # Save the password BEFORE the repository exists, so it can never be lost.
  RESTIC_PW="$(openssl rand -hex 32)"
  info "saving the secrets to Bitwarden as $ITEM"
  bw get template item \
    | PW="$RESTIC_PW" HB="$HC_BACKUP" HR="$HC_RESTORE" jq --arg name "$ITEM" --arg repo "$REPOSITORY" '
        .type = 2 | .secureNote = {type: 0} | .name = $name
        | .notes = "Created by infra/new-tenant.sh"
        | .fields = [
            {name: "restic-password",           value: $ENV.PW, type: 1},
            {name: "healthcheck-uuid",          value: $ENV.HB, type: 1},
            {name: "healthcheck-restore-uuid",  value: $ENV.HR, type: 1},
            {name: "repository",                value: $repo,   type: 0}
          ]' \
    | bw encode | bw create item >/dev/null
  bw get item "$ITEM" >/dev/null || die "the Bitwarden item was not created"
  bw sync >/dev/null
fi

# ---- 3. Storage Box folder and restic repository -----------------------------
SFTP_OPTS=(-P "$STORAGEBOX_PORT" -i "$STORAGEBOX_KEY" -o StrictHostKeyChecking=accept-new)
if printf 'ls %s\n' "$NAME" | sftp "${SFTP_OPTS[@]}" -b - "$SB" >/dev/null 2>&1; then
  info "Storage Box folder $NAME already exists"
else
  info "creating Storage Box folder $NAME"
  printf 'mkdir %s\n' "$NAME" | sftp "${SFTP_OPTS[@]}" -b - "$SB" >/dev/null \
    || die "could not create the Storage Box folder $NAME"
fi

SFTP_CMD="ssh -p $STORAGEBOX_PORT -i $STORAGEBOX_KEY -o StrictHostKeyChecking=accept-new $SB -s sftp"
printf '%s' "$RESTIC_PW" > "$TMP/restic-password"
export RESTIC_REPOSITORY="$REPOSITORY"
export RESTIC_PASSWORD_FILE="$TMP/restic-password"
if restic -o sftp.command="$SFTP_CMD" cat config >/dev/null 2>&1; then
  info "restic repository already initialised"
else
  info "initialising restic repository $REPOSITORY"
  restic -o sftp.command="$SFTP_CMD" init >/dev/null || die "restic init failed"
fi

# ---- 4. tenant file ---------------------------------------------------------
if [ -e "$CUSTOMER_FILE" ]; then
  info "tenant file already exists, keeping it: $CUSTOMER_FILE"
else
  info "writing $CUSTOMER_FILE"
  cat > "$CUSTOMER_FILE" <<EOF
environment: $ENVIRONMENT
subdomain: $NAME
seed:
  profile: $PROFILE
admin:
  email: $EMAIL
backup:
  enabled: true
  repository: "$REPOSITORY"
  sshHost: $STORAGEBOX_HOST
  sshUser: $STORAGEBOX_USER
  sshPort: $STORAGEBOX_PORT
  healthcheck:
    enabled: true
EOF
fi

# ---- 5. Kubernetes secret and helm release ----------------------------------
printf '%s' "$HC_BACKUP"  > "$TMP/healthcheck-uuid"
printf '%s' "$HC_RESTORE" > "$TMP/healthcheck-restore-uuid"
kubectl get namespace "$NAME" >/dev/null 2>&1 || kubectl create namespace "$NAME"
info "creating the Secret $NAME-restic-creds"
kubectl create secret generic "$NAME-restic-creds" -n "$NAME" \
  --from-file=password="$TMP/restic-password" \
  --from-file=ssh-key="$STORAGEBOX_KEY" \
  --from-file=healthcheck-uuid="$TMP/healthcheck-uuid" \
  --from-file=healthcheck-restore-uuid="$TMP/healthcheck-restore-uuid" \
  --dry-run=client -o yaml | kubectl apply -n "$NAME" -f - >/dev/null

EXTRA=()
[ "$STAGING" -eq 0 ] || EXTRA+=(--set "tls.clusterIssuer=letsencrypt-staging")
wait_for_dns "$NAME.$BASE_DOMAIN"
info "installing $NAME"
helm install "$NAME" "$REPO_ROOT/chart" -n "$NAME" \
  -f "$ENV_FILE" -f "$CUSTOMER_FILE" ${EXTRA[@]+"${EXTRA[@]}"} >/dev/null

# ---- 6. first backup ---------------------------------------------------------
if [ "$FIRST_BACKUP" -eq 1 ]; then
  info "waiting for paperless (the first image pull can take a few minutes)"
  kubectl rollout status "deploy/$NAME-paperless" -n "$NAME" --timeout=15m
  JOB="$NAME-first-backup"
  info "running the first backup"
  kubectl create job --from="cronjob/$NAME-backup" "$JOB" -n "$NAME" >/dev/null
  if ! kubectl wait --for=condition=complete "job/$JOB" -n "$NAME" --timeout=10m >/dev/null; then
    kubectl logs "job/$JOB" -n "$NAME" | tail -20 >&2
    die "the first backup failed (see the log above)"
  fi
  kubectl logs "job/$JOB" -n "$NAME" | tail -3
fi

cat <<EOF

Tenant $NAME is installed.
  URL:             https://$NAME.$BASE_DOMAIN
  Admin user:      admin
  Admin password:  kubectl get secret $NAME-secrets -n $NAME -o jsonpath="{.data.admin-password}" | base64 -d
  Commit the tenant file:  cd $TENANTS_DIR && git add customers/$NAME.yaml && git commit -m "Add tenant $NAME"
EOF
