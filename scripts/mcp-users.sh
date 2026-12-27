#!/usr/bin/env bash
# Provision demo users and confidential test clients in Keycloak's `homelab`
# realm via `kubectl exec` into deploy/keycloak and `/opt/keycloak/bin/kcadm.sh`.
#
# - Idempotent: keeps existing users and saved credentials, resets realm role
#   mappings to the exact table below (removing any extra roles), and reconciles
#   client flags, lifespan, and audience mappers.
# - Read-only rootfs safe: kcadm uses a temporary config file under /tmp inside
#   the pod and removes it on exit.
# - No secret in local argv or stdout: admin credentials come from pod env
#   (KC_BOOTSTRAP_ADMIN_USERNAME / KC_BOOTSTRAP_ADMIN_PASSWORD), and generated
#   passwords/secrets are streamed over stdin and saved only to OUT_ENV (0600).
# - Compatible with macOS bash 3.2 and `set -euo pipefail`.
set -euo pipefail

NS="${NS:-ai-identity}"
DEPLOY="${DEPLOY:-deploy/keycloak}"
REALM="${REALM:-homelab}"
KEYCLOAK_LOCAL_URL="${KEYCLOAK_LOCAL_URL:-http://127.0.0.1:8080}"
AUDIENCE="${AUDIENCE:-mcp-gateway}"
OUT_DIR="${OUT_DIR:-$HOME/.config/secure-ai-gateway}"
OUT_ENV="${OUT_ENV:-$OUT_DIR/mcp-oidc.env}"

rand_hex() { openssl rand -hex "$1"; }

# Read an existing KEY=VALUE from OUT_ENV without executing it.
read_saved() {
  local key=$1
  if [[ ! -f "$OUT_ENV" ]]; then
    return 0
  fi
  awk -F= -v k="$key" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$OUT_ENV"
}

get_or_gen() {
  local key=$1 bytes=$2 val
  val="$(read_saved "$key")"
  if [[ -n "$val" ]]; then
    printf '%s' "$val"
  else
    rand_hex "$bytes"
  fi
}

DEMO_READER_PASSWORD="$(get_or_gen DEMO_READER_PASSWORD 24)"
DEMO_OPERATOR_PASSWORD="$(get_or_gen DEMO_OPERATOR_PASSWORD 24)"
DEMO_NOROLE_PASSWORD="$(get_or_gen DEMO_NOROLE_PASSWORD 24)"

MCP_TEST_READER_CLIENT_SECRET="$(get_or_gen MCP_TEST_READER_CLIENT_SECRET 24)"
MCP_TEST_OPERATOR_CLIENT_SECRET="$(get_or_gen MCP_TEST_OPERATOR_CLIENT_SECRET 24)"
MCP_TEST_NOROLE_CLIENT_SECRET="$(get_or_gen MCP_TEST_NOROLE_CLIENT_SECRET 24)"
MCP_TEST_NOAUD_CLIENT_SECRET="$(get_or_gen MCP_TEST_NOAUD_CLIENT_SECRET 24)"
MCP_TEST_EXPIRED_CLIENT_SECRET="$(get_or_gen MCP_TEST_EXPIRED_CLIENT_SECRET 24)"

# Build the in-pod provisioning script and stream it over stdin so no password
# or client secret ever appears in local argv or process listings.
{
  cat <<'HEADER'
set -eu
export HOME=/tmp
KCADM=/opt/keycloak/bin/kcadm.sh
CFG="$(mktemp /tmp/kcadm.XXXXXX)"
cleanup() { rm -f "$CFG"; }
trap cleanup EXIT INT TERM

if [ -z "${KC_BOOTSTRAP_ADMIN_USERNAME:-}" ] || [ -z "${KC_BOOTSTRAP_ADMIN_PASSWORD:-}" ]; then
  echo "missing KC_BOOTSTRAP_ADMIN_USERNAME or KC_BOOTSTRAP_ADMIN_PASSWORD in pod env" >&2
  exit 1
fi
HEADER

  printf 'REALM=%s\n' "'$REALM'"
  printf 'KEYCLOAK_LOCAL_URL=%s\n' "'$KEYCLOAK_LOCAL_URL'"
  printf 'AUDIENCE=%s\n' "'$AUDIENCE'"
  printf 'DEMO_READER_PASSWORD=%s\n' "'$DEMO_READER_PASSWORD'"
  printf 'DEMO_OPERATOR_PASSWORD=%s\n' "'$DEMO_OPERATOR_PASSWORD'"
  printf 'DEMO_NOROLE_PASSWORD=%s\n' "'$DEMO_NOROLE_PASSWORD'"
  printf 'MCP_TEST_READER_CLIENT_SECRET=%s\n' "'$MCP_TEST_READER_CLIENT_SECRET'"
  printf 'MCP_TEST_OPERATOR_CLIENT_SECRET=%s\n' "'$MCP_TEST_OPERATOR_CLIENT_SECRET'"
  printf 'MCP_TEST_NOROLE_CLIENT_SECRET=%s\n' "'$MCP_TEST_NOROLE_CLIENT_SECRET'"
  printf 'MCP_TEST_NOAUD_CLIENT_SECRET=%s\n' "'$MCP_TEST_NOAUD_CLIENT_SECRET'"
  printf 'MCP_TEST_EXPIRED_CLIENT_SECRET=%s\n' "'$MCP_TEST_EXPIRED_CLIENT_SECRET'"

  cat <<'BODY'
"$KCADM" config credentials \
  --config "$CFG" \
  --server "$KEYCLOAK_LOCAL_URL" \
  --realm master \
  --user "$KC_BOOTSTRAP_ADMIN_USERNAME" \
  --password "$KC_BOOTSTRAP_ADMIN_PASSWORD" >/dev/null

ensure_role() {
  role=$1
  if ! "$KCADM" get "roles/$role" -r "$REALM" --config "$CFG" >/dev/null 2>&1; then
    "$KCADM" create roles -r "$REALM" -s "name=$role" --config "$CFG" >/dev/null
  fi
}

sync_user_roles() {
  uid=$1
  want=$2
  current="$("$KCADM" get "users/$uid/role-mappings/realm" -r "$REALM" \
    --fields name --format csv --noquotes --config "$CFG" | tr -d '\r')"
  for r in $current; do
    if [ -n "$r" ] && [ "$r" != "$want" ]; then
      "$KCADM" remove-roles -r "$REALM" --uid "$uid" --rolename "$r" --config "$CFG" >/dev/null
    fi
  done
  if [ -n "$want" ]; then
    "$KCADM" add-roles -r "$REALM" --uid "$uid" --rolename "$want" --config "$CFG" >/dev/null
  fi
}

ensure_demo_user() {
  uname=$1
  role=$2
  pw=$3
  uid="$("$KCADM" get users -r "$REALM" -q "username=$uname" -q exact=true \
    --fields id --format csv --noquotes --config "$CFG" | tr -d '\r' | head -n 1)"
  if [ -z "$uid" ]; then
    "$KCADM" create users -r "$REALM" \
      -s "username=$uname" \
      -s enabled=true \
      -s emailVerified=true \
      -s "email=${uname}@example.test" \
      -s firstName=Demo \
      -s "lastName=$uname" \
      -s 'requiredActions=[]' \
      --config "$CFG" >/dev/null
    uid="$("$KCADM" get users -r "$REALM" -q "username=$uname" -q exact=true \
      --fields id --format csv --noquotes --config "$CFG" | tr -d '\r' | head -n 1)"
  else
    "$KCADM" update "users/$uid" -r "$REALM" \
      -s enabled=true \
      -s emailVerified=true \
      -s 'requiredActions=[]' \
      --config "$CFG" >/dev/null
  fi
  "$KCADM" set-password -r "$REALM" --userid "$uid" --new-password "$pw" --config "$CFG" >/dev/null
  sync_user_roles "$uid" "$role"
  printf 'user    %-18s role=%s\n' "$uname" "${role:-none}"
}

ensure_audience_mapper() {
  cid_uuid=$1
  want_aud=$2
  mapper_name="mcp-gateway-audience"
  existing="$("$KCADM" get "clients/$cid_uuid/protocol-mappers/models" -r "$REALM" \
    --fields id,name,protocolMapper --format csv --noquotes --config "$CFG" | tr -d '\r')"
  found_id=""
  while IFS=, read -r mid mname mtype; do
    [ -n "$mid" ] || continue
    if [ "$want_aud" = "0" ]; then
      if [ "$mname" = "$mapper_name" ] || [ "$mtype" = "oidc-audience-mapper" ]; then
        "$KCADM" delete "clients/$cid_uuid/protocol-mappers/models/$mid" -r "$REALM" --config "$CFG" >/dev/null
      fi
    else
      if [ "$mname" = "$mapper_name" ]; then
        found_id="$mid"
      fi
    fi
  done <<EOF
$existing
EOF
  if [ "$want_aud" = "1" ]; then
    if [ -n "$found_id" ]; then
      "$KCADM" update "clients/$cid_uuid/protocol-mappers/models/$found_id" -r "$REALM" \
        -s "id=$found_id" \
        -s "name=$mapper_name" \
        -s protocol=openid-connect \
        -s protocolMapper=oidc-audience-mapper \
        -s consentRequired=false \
        -s "config.\"included.custom.audience\"=$AUDIENCE" \
        -s 'config."id.token.claim"=false' \
        -s 'config."access.token.claim"=true' \
        --config "$CFG" >/dev/null
    else
      "$KCADM" create "clients/$cid_uuid/protocol-mappers/models" -r "$REALM" \
        -s "name=$mapper_name" \
        -s protocol=openid-connect \
        -s protocolMapper=oidc-audience-mapper \
        -s consentRequired=false \
        -s "config.\"included.custom.audience\"=$AUDIENCE" \
        -s 'config."id.token.claim"=false' \
        -s 'config."access.token.claim"=true' \
        --config "$CFG" >/dev/null
    fi
  fi
}

ensure_test_client() {
  cid=$1
  role=$2
  want_aud=$3
  lifespan=$4
  csec=$5
  cid_uuid="$("$KCADM" get clients -r "$REALM" -q "clientId=$cid" \
    --fields id --format csv --noquotes --config "$CFG" | tr -d '\r' | head -n 1)"
  if [ -z "$cid_uuid" ]; then
    "$KCADM" create clients -r "$REALM" \
      -s "clientId=$cid" \
      -s enabled=true \
      -s protocol=openid-connect \
      -s publicClient=false \
      -s serviceAccountsEnabled=true \
      -s standardFlowEnabled=false \
      -s directAccessGrantsEnabled=false \
      -s implicitFlowEnabled=false \
      -s clientAuthenticatorType=client-secret \
      -s "secret=$csec" \
      -s "attributes.\"access.token.lifespan\"=$lifespan" \
      --config "$CFG" >/dev/null
    cid_uuid="$("$KCADM" get clients -r "$REALM" -q "clientId=$cid" \
      --fields id --format csv --noquotes --config "$CFG" | tr -d '\r' | head -n 1)"
  else
    "$KCADM" update "clients/$cid_uuid" -r "$REALM" \
      -s enabled=true \
      -s publicClient=false \
      -s serviceAccountsEnabled=true \
      -s standardFlowEnabled=false \
      -s directAccessGrantsEnabled=false \
      -s implicitFlowEnabled=false \
      -s clientAuthenticatorType=client-secret \
      -s "secret=$csec" \
      -s "attributes.\"access.token.lifespan\"=$lifespan" \
      --config "$CFG" >/dev/null
  fi
  ensure_audience_mapper "$cid_uuid" "$want_aud"
  sa_uid="$("$KCADM" get "clients/$cid_uuid/service-account-user" -r "$REALM" \
    --fields id --format csv --noquotes --config "$CFG" | tr -d '\r' | head -n 1)"
  sync_user_roles "$sa_uid" "$role"
  printf 'client  %-18s role=%-8s aud=%s lifespan=%s\n' \
    "$cid" "${role:-none}" "$want_aud" "${lifespan:-default}"
}

ensure_role reader
ensure_role operator

ensure_demo_user demo-reader   reader   "$DEMO_READER_PASSWORD"
ensure_demo_user demo-operator operator "$DEMO_OPERATOR_PASSWORD"
ensure_demo_user demo-norole   ""       "$DEMO_NOROLE_PASSWORD"

ensure_test_client mcp-test-reader   reader   1 "" "$MCP_TEST_READER_CLIENT_SECRET"
ensure_test_client mcp-test-operator operator 1 "" "$MCP_TEST_OPERATOR_CLIENT_SECRET"
ensure_test_client mcp-test-norole   ""       1 "" "$MCP_TEST_NOROLE_CLIENT_SECRET"
ensure_test_client mcp-test-noaud    reader   0 "" "$MCP_TEST_NOAUD_CLIENT_SECRET"
ensure_test_client mcp-test-expired  reader   1 1  "$MCP_TEST_EXPIRED_CLIENT_SECRET"
BODY
} | kubectl -n "$NS" exec -i "$DEPLOY" -- sh -s

mkdir -p "$(dirname "$OUT_ENV")"
chmod 700 "$(dirname "$OUT_ENV")"
(
  umask 077
  tmp="${OUT_ENV}.tmp.$$"
  cat >"$tmp" <<EOF
# Keycloak homelab realm demo users and test clients (generated by scripts/mcp-users.sh)
DEMO_READER_USER=demo-reader
DEMO_READER_PASSWORD=$DEMO_READER_PASSWORD
DEMO_OPERATOR_USER=demo-operator
DEMO_OPERATOR_PASSWORD=$DEMO_OPERATOR_PASSWORD
DEMO_NOROLE_USER=demo-norole
DEMO_NOROLE_PASSWORD=$DEMO_NOROLE_PASSWORD
MCP_TEST_READER_CLIENT_ID=mcp-test-reader
MCP_TEST_READER_CLIENT_SECRET=$MCP_TEST_READER_CLIENT_SECRET
MCP_TEST_OPERATOR_CLIENT_ID=mcp-test-operator
MCP_TEST_OPERATOR_CLIENT_SECRET=$MCP_TEST_OPERATOR_CLIENT_SECRET
MCP_TEST_NOROLE_CLIENT_ID=mcp-test-norole
MCP_TEST_NOROLE_CLIENT_SECRET=$MCP_TEST_NOROLE_CLIENT_SECRET
MCP_TEST_NOAUD_CLIENT_ID=mcp-test-noaud
MCP_TEST_NOAUD_CLIENT_SECRET=$MCP_TEST_NOAUD_CLIENT_SECRET
MCP_TEST_EXPIRED_CLIENT_ID=mcp-test-expired
MCP_TEST_EXPIRED_CLIENT_SECRET=$MCP_TEST_EXPIRED_CLIENT_SECRET
EOF
  chmod 600 "$tmp"
  mv "$tmp" "$OUT_ENV"
)
echo "wrote   $OUT_ENV (mode 600)"
