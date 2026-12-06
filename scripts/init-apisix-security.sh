#!/usr/bin/env bash
# Gateway-wide access control, through the APISIX Admin API:
#
#   global_rules/default-deny    {"auth-guard": {}}: every route needs an auth
#                                plugin, or the label auth=public (403 otherwise)
#   plugin_configs/auth-oidc     openid-connect: Keycloak access tokens (realm "scp",
#                                audience scp-gateway), verified locally via JWKS
#   plugin_configs/auth-forward  forward-auth: each request is decided by
#                                FORWARD_AUTH_URI (default: authnz-service)
#
# A route opts into one method with "plugin_config_id": "auth-oidc" | "auth-forward"
# (see seed/apisix-seed.sh).
#
# Idempotent: every object is written with PUT and a fixed ID, so a re-run
# resets them to the definitions below (e.g. after changing FORWARD_AUTH_URI or
# KEYCLOAK_PUBLIC_URL in .env).
#
# Requires APISIX to be up; uses APISIX_ADMIN_KEY from .env (sent from a file
# descriptor, never on the command line).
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
: "${APISIX_ADMIN_KEY:?must be set in .env}"
: "${KEYCLOAK_PUBLIC_URL:?must be set in .env}"
FORWARD_AUTH_URI="${FORWARD_AUTH_URI:-http://authnz-service:5001/auth/validate}"

ADMIN_API="${APISIX_ADMIN_URL:-http://127.0.0.1:9180}/apisix/admin"
ISSUER="${KEYCLOAK_PUBLIC_URL%/}/realms/scp"
# Back-channel URL: APISIX fetches discovery and JWKS inside scp-net.
DISCOVERY="http://keycloak:8080/realms/scp/.well-known/openid-configuration"

admin() { # admin METHOD PATH  (JSON body on stdin)
    curl --fail-with-body -sS -X "$1" \
        -H @<(printf 'X-API-KEY: %s\n' "$APISIX_ADMIN_KEY") \
        -H 'Content-Type: application/json' \
        "$ADMIN_API$2" -d @-
}
put() { # put PATH WHAT  (JSON body on stdin)
    if admin PUT "$1" >/dev/null; then
        echo "$2: ok"
    else
        echo "error: writing $2 failed" >&2
        exit 1
    fi
}

# Wait for the Admin API (APISIX may still be starting).
for i in $(seq 1 30); do
    if curl -fs -o /dev/null -H @<(printf 'X-API-KEY: %s\n' "$APISIX_ADMIN_KEY") "$ADMIN_API/routes"; then
        break
    fi
    if [[ $i -eq 30 ]]; then
        echo "error: APISIX Admin API not reachable at $ADMIN_API" >&2
        exit 1
    fi
    sleep 2
done

jq -n '{plugins: {"auth-guard": {}}}' | put /global_rules/default-deny "global rule default-deny"

jq -n --arg discovery "$DISCOVERY" --arg issuer "$ISSUER" '{
    desc: "Keycloak access tokens (realm scp, audience scp-gateway)",
    plugins: {
        "openid-connect": {
            discovery: $discovery,
            client_id: "scp-gateway",
            bearer_only: true,
            use_jwks: true,
            set_userinfo_header: false,
            claim_validator: {
                issuer: { valid_issuers: [$issuer] },
                audience: { required: true, match_with_client_id: true }
            }
        }
    }
}' | put /plugin_configs/auth-oidc "plugin_config auth-oidc"

# "$uri" is an nginx variable resolved by APISIX, not a shell variable.
# shellcheck disable=SC2016
jq -n --arg uri "$FORWARD_AUTH_URI" '{
    desc: "forward-auth: API key or Keycloak token, decided by the auth service",
    plugins: {
        "forward-auth": {
            uri: $uri,
            request_method: "GET",
            request_headers: ["Authorization", "X-API-Key"],
            extra_headers: { "X-Original-Path": "$uri" },
            upstream_headers: ["X-User-Id", "X-User-Roles", "X-Auth-Method", "X-Client-Id"],
            client_headers: ["WWW-Authenticate"],
            timeout: 3000,
            allow_degradation: false
        }
    }
}' | put /plugin_configs/auth-forward "plugin_config auth-forward"
