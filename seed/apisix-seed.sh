#!/bin/bash
# APISIX routes for services discovered through Consul.
#
# Each route's upstream uses `discovery_type: consul` + `service_name`, so its
# nodes come from Consul (healthy instances only) instead of a static list.
# Register the services first with seed/consul-seed.sh.
#
# Every route needs authentication (global rule "default-deny"). The plugin
# configs come from scripts/init-apisix-security.sh (run by up.sh):
#   auth-oidc     Bearer token from Keycloak (realm scp, audience scp-gateway)
#   auth-forward  decided by authnz-service: X-API-Key or Keycloak token,
#                 plus its per-path policies (authnz-service/policies.json)
#
# Safe to re-run: every object is created with PUT and a fixed ID.
set -euo pipefail

ADMIN_API="http://localhost:9180/apisix/admin"

# Admin key from the repo's .env (template: .env.example). The header is read
# from a file descriptor so the key never appears on the command line.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
set -a
# shellcheck disable=SC1091
. "$SCRIPT_DIR/../.env"
set +a
API_KEY="${APISIX_ADMIN_KEY:?APISIX_ADMIN_KEY not set in .env}"
admin() {
  curl --fail-with-body -sS -H @<(printf 'X-API-KEY: %s\n' "$API_KEY") \
    -H "Content-Type: application/json" "$@"
}

# mock-service (Consul: seed/consul-seed.sh), the same service behind both methods:
#   /mock-service/<path>     ->  <instance>/<path>   auth-oidc
#   /mock-service-fa/<path>  ->  <instance>/<path>   auth-forward
# "$1" below is APISIX's regex_uri capture group, not a shell variable.
# shellcheck disable=SC2016
admin -X PUT "$ADMIN_API/routes/mock-service-route" \
  -d '{
    "name": "mock-service-route",
    "uris": [
      "/mock-service",
      "/mock-service/*"
    ],
    "plugin_config_id": "auth-oidc",
    "upstream": {
      "type": "roundrobin",
      "discovery_type": "consul",
      "service_name": "mock-service"
    },
    "plugins": {
      "proxy-rewrite": {
        "regex_uri": [
          "^/mock-service/?(.*)$",
          "/$1"
        ]
      }
    }
  }' | jq .

# shellcheck disable=SC2016
admin -X PUT "$ADMIN_API/routes/mock-service-fa-route" \
  -d '{
    "name": "mock-service-fa-route",
    "uris": [
      "/mock-service-fa",
      "/mock-service-fa/*"
    ],
    "plugin_config_id": "auth-forward",
    "upstream": {
      "type": "roundrobin",
      "discovery_type": "consul",
      "service_name": "mock-service"
    },
    "plugins": {
      "proxy-rewrite": {
        "regex_uri": [
          "^/mock-service-fa/?(.*)$",
          "/$1"
        ]
      }
    }
  }' | jq .
