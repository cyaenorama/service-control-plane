#!/bin/bash

CONSUL_HTTP_ADDR=http://127.0.0.1:8500

# Consul ACLs deny anonymous requests: every call below sends the registrar
# token from the repo's .env (template: .env.example). The header is read from
# a file descriptor so the token never appears on the command line.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
set -a
# shellcheck disable=SC1091
. "$SCRIPT_DIR/../.env"
set +a
CONSUL_TOKEN="${CONSUL_REGISTRAR_TOKEN:?CONSUL_REGISTRAR_TOKEN not set in .env}"
curl() {
  command curl -H @<(printf 'X-Consul-Token: %s\n' "$CONSUL_TOKEN") "$@"
}

curl --fail-with-body -X PUT \
  "$CONSUL_HTTP_ADDR/v1/agent/service/register" \
  -H "Content-Type: application/json" \
  -d '{
    "ID": "mock-service_ins-1",
    "Name": "mock-service",
    "Address": "192.168.0.106",
    "Port": 3001,
    "Tags": [],
    "Meta": {},
    "Check": {
      "TLSSkipVerify": true,
      "Method": "GET",
      "HTTP": "http://192.168.0.106:3001/health",
      "Interval": "15s",
      "Timeout": "5s",
      "Status": "critical",
      "SuccessBeforePassing": 2,
      "FailuresBeforeWarning": 2,
      "FailuresBeforeCritical": 5
    }
  }'

# curl -X PUT "$CONSUL_HTTP_ADDR/v1/agent/reload"
# curl -X PUT "$CONSUL_HTTP_ADDR/v1/agent/service/deregister/user-service-1"
# curl -X PUT "$CONSUL_HTTP_ADDR/v1/agent/service/maintenance/user-service-1?enable=true&reason=deploy"
# curl "$CONSUL_HTTP_ADDR/v1/agent/checks"
# curl "$CONSUL_HTTP_ADDR/v1/agent/service/user-service-1"
# curl "$CONSUL_HTTP_ADDR/v1/agent/services"

# curl "$CONSUL_HTTP_ADDR/v1/catalog/datacenters"
# curl "$CONSUL_HTTP_ADDR/v1/catalog/nodes"
# curl "$CONSUL_HTTP_ADDR/v1/catalog/node/server-1"
# curl "$CONSUL_HTTP_ADDR/v1/catalog/services"
# curl "$CONSUL_HTTP_ADDR/v1/catalog/service/user-service"

# curl "$CONSUL_HTTP_ADDR/v1/health/checks/user-service"
# curl "$CONSUL_HTTP_ADDR/v1/health/node/consul-instance-1"
# curl "$CONSUL_HTTP_ADDR/v1/health/service/user-service?near=_agent"
# curl "$CONSUL_HTTP_ADDR/v1/health/service/user-service?passing=true"
# curl "$CONSUL_HTTP_ADDR/v1/health/service/user-service?passing=true&tag=primary"
# curl "$CONSUL_HTTP_ADDR/v1/health/service/user-service"
# curl "$CONSUL_HTTP_ADDR/v1/health/state/critical"
