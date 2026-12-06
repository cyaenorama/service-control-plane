#!/usr/bin/env bash
# Set up the Keycloak realm the gateway trusts.
#
#   realm "scp"
#     realm role       mock-service:read     example permission (policies.json, routes)
#     client           scp-gateway           the API audience: tokens for the gateway
#                                            must carry aud=scp-gateway (no login flows)
#     client           scp-demo-client       confidential, client_credentials only;
#                                            secret KEYCLOAK_DEMO_CLIENT_SECRET from .env;
#                                            audience mapper -> scp-gateway; its service
#                                            account has mock-service:read, and its role
#                                            scope is limited to that role (no full scope)
#
# Ends by fetching a demo token and checking its iss / aud / roles.
#
# Idempotent: safe to re-run. The demo client's settings and secret are reset
# to the values below and in .env, so rotating KEYCLOAK_DEMO_CLIENT_SECRET only
# needs a re-run.
#
# Talks to Keycloak on KEYCLOAK_LOCAL_URL (default http://127.0.0.1:8180) as the
# bootstrap admin. Secrets go through stdin, environment or a file descriptor,
# never on a command line.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ ! -f "$ROOT_DIR/.env" ]]; then
    echo "error: $ROOT_DIR/.env not found (copy .env.example and fill it in)" >&2
    exit 1
fi
set -a
# shellcheck disable=SC1091
. "$ROOT_DIR/.env"
set +a
: "${KEYCLOAK_ADMIN_PASSWORD:?must be set in .env}"
: "${KEYCLOAK_DEMO_CLIENT_SECRET:?must be set in .env}"
: "${KEYCLOAK_PUBLIC_URL:?must be set in .env}"

KC="${KEYCLOAK_LOCAL_URL:-http://127.0.0.1:8180}"
REALM=scp
ROLE=mock-service:read
AUDIENCE_CLIENT=scp-gateway
DEMO_CLIENT=scp-demo-client
ISSUER="${KEYCLOAK_PUBLIC_URL%/}/realms/$REALM"

BODY="$(mktemp)"
trap 'rm -f "$BODY"' EXIT

# --- wait until Keycloak answers --------------------------------------------
for i in $(seq 1 90); do
    if curl -fsS -o /dev/null "$KC/realms/master"; then
        break
    fi
    if [[ $i -eq 90 ]]; then
        echo "error: Keycloak not reachable at $KC" >&2
        exit 1
    fi
    sleep 2
done

# --- admin token (password from stdin) ---------------------------------------
TOKEN="$(printf '%s' "$KEYCLOAK_ADMIN_PASSWORD" |
    curl -fsS "$KC/realms/master/protocol/openid-connect/token" \
        -d grant_type=password -d client_id=admin-cli -d username=admin \
        --data-urlencode password@- | jq -r .access_token)"
if [[ -z "$TOKEN" || "$TOKEN" == null ]]; then
    echo "error: could not log in to Keycloak as admin" >&2
    exit 1
fi

# api METHOD PATH [curl args...]: admin REST call below /admin/realms. Prints the
# HTTP status; the response body is in $BODY.
api() {
    local method=$1 path=$2
    shift 2
    curl -sS -X "$method" -o "$BODY" -w '%{http_code}' \
        -H @<(printf 'Authorization: Bearer %s\n' "$TOKEN") \
        -H 'Content-Type: application/json' \
        "$KC/admin/realms$path" "$@"
}
expect() { # expect "<allowed codes>" <code> <what>
    if [[ " $1 " != *" $2 "* ]]; then
        echo "error: $3 failed (HTTP $2): $(head -c 400 "$BODY")" >&2
        exit 1
    fi
}

# --- realm ------------------------------------------------------------------
code="$(api GET "/$REALM")"
if [[ $code == 404 ]]; then
    expect 201 "$(api POST "" -d "{\"realm\":\"$REALM\",\"enabled\":true}")" "create realm $REALM"
    echo "realm $REALM: created"
else
    expect 200 "$code" "read realm $REALM"
    echo "realm $REALM: exists"
fi

# --- realm role -------------------------------------------------------------
code="$(api GET "/$REALM/roles/$ROLE")"
if [[ $code == 404 ]]; then
    expect 201 "$(api POST "/$REALM/roles" \
        -d "{\"name\":\"$ROLE\",\"description\":\"Example permission: read mock-service\"}")" "create role $ROLE"
    echo "role $ROLE: created"
else
    expect 200 "$code" "read role $ROLE"
    echo "role $ROLE: exists"
fi
code="$(api GET "/$REALM/roles/$ROLE")"
expect 200 "$code" "read role $ROLE"
role_json="$(jq -c '{id, name}' "$BODY")"

# ensure_client CLIENT_ID JSON: create or update a client; prints its internal id.
ensure_client() {
    local client_id=$1 json=$2 code id
    code="$(api GET "/$REALM/clients?clientId=$client_id")"
    expect 200 "$code" "look up client $client_id"
    id="$(jq -r '.[0].id // empty' "$BODY")"
    if [[ -z $id ]]; then
        expect 201 "$(api POST "/$REALM/clients" -d @- <<<"$json")" "create client $client_id"
        code="$(api GET "/$REALM/clients?clientId=$client_id")"
        id="$(jq -r '.[0].id' "$BODY")"
        echo "client $client_id: created" >&2
    else
        expect 204 "$(api PUT "/$REALM/clients/$id" -d @- <<<"$json")" "update client $client_id"
        echo "client $client_id: updated" >&2
    fi
    printf '%s' "$id"
}

# --- client scp-gateway (audience only) -------------------------------------
ensure_client "$AUDIENCE_CLIENT" "$(jq -nc --arg c "$AUDIENCE_CLIENT" '{
    clientId: $c, name: "API gateway (token audience)", enabled: true,
    protocol: "openid-connect", publicClient: false,
    standardFlowEnabled: false, implicitFlowEnabled: false,
    directAccessGrantsEnabled: false, serviceAccountsEnabled: false
}')" >/dev/null

# --- client scp-demo-client (client_credentials) ----------------------------
# The secret comes from the environment (jq's env), not from jq's arguments.
demo_id="$(ensure_client "$DEMO_CLIENT" "$(jq -nc --arg c "$DEMO_CLIENT" '{
    clientId: $c, name: "Demo client for the example routes", enabled: true,
    protocol: "openid-connect", publicClient: false,
    clientAuthenticatorType: "client-secret", secret: env.KEYCLOAK_DEMO_CLIENT_SECRET,
    standardFlowEnabled: false, implicitFlowEnabled: false,
    directAccessGrantsEnabled: false, serviceAccountsEnabled: true,
    fullScopeAllowed: false
}')")"

# audience mapper: aud += scp-gateway
expect 200 "$(api GET "/$REALM/clients/$demo_id/protocol-mappers/models")" "list mappers"
if [[ -z "$(jq -r '.[] | select(.name == "audience-scp-gateway") | .id' "$BODY")" ]]; then
    expect 201 "$(api POST "/$REALM/clients/$demo_id/protocol-mappers/models" -d @- <<EOF
{"name":"audience-scp-gateway","protocol":"openid-connect","protocolMapper":"oidc-audience-mapper",
 "config":{"included.client.audience":"$AUDIENCE_CLIENT","access.token.claim":"true",
           "id.token.claim":"false","introspection.token.claim":"true"}}
EOF
    )" "create audience mapper"
    echo "mapper audience-scp-gateway: created"
else
    echo "mapper audience-scp-gateway: exists"
fi

# service account gets the example role
expect 200 "$(api GET "/$REALM/clients/$demo_id/service-account-user")" "read service account"
sa_id="$(jq -r .id "$BODY")"
expect 200 "$(api GET "/$REALM/users/$sa_id/role-mappings/realm")" "read role mappings"
if jq -e --arg r "$ROLE" 'any(.[]; .name == $r)' "$BODY" >/dev/null; then
    echo "service account role $ROLE: present"
else
    expect 204 "$(api POST "/$REALM/users/$sa_id/role-mappings/realm" -d "[$role_json]")" "grant $ROLE"
    echo "service account role $ROLE: granted"
fi

# role scope: only this role may appear in the client's tokens
expect 200 "$(api GET "/$REALM/clients/$demo_id/scope-mappings/realm")" "read scope mappings"
if jq -e --arg r "$ROLE" 'any(.[]; .name == $r)' "$BODY" >/dev/null; then
    echo "client role scope $ROLE: present"
else
    expect 204 "$(api POST "/$REALM/clients/$demo_id/scope-mappings/realm" -d "[$role_json]")" "add $ROLE to client scope"
    echo "client role scope $ROLE: added"
fi

# --- verify: a demo token as clients will see it -----------------------------
jwt_payload() { # decode the payload of a JWT (base64url) from stdin
    local p
    p="$(cut -d. -f2 | tr '_-' '/+')"
    while (( ${#p} % 4 )); do p+="="; done
    base64 -d <<<"$p"
}
access_token="$(printf '%s' "$KEYCLOAK_DEMO_CLIENT_SECRET" |
    curl -fsS "$KC/realms/$REALM/protocol/openid-connect/token" \
        -d grant_type=client_credentials -d client_id="$DEMO_CLIENT" \
        --data-urlencode client_secret@- | jq -r .access_token)"
claims="$(jwt_payload <<<"$access_token")"
if ! jq -e --arg iss "$ISSUER" --arg aud "$AUDIENCE_CLIENT" --arg role "$ROLE" '
        .iss == $iss
        and ((.aud | if type == "array" then . else [.] end) | index($aud))
        and (.realm_access.roles | index($role))' <<<"$claims" >/dev/null; then
    echo "error: demo token does not look right:" >&2
    jq '{iss, aud, azp, realm_access}' <<<"$claims" >&2
    exit 1
fi
echo "verified: $DEMO_CLIENT token has iss=$ISSUER, aud includes $AUDIENCE_CLIENT, role $ROLE"
