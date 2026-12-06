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
    "ID": "geolocation-service-1",
    "Name": "geolocation-service",
    "Tags": ["v1", "primary"],
    "Address": "172.30.10.8",
    "Port": 4001,
    "Meta": {
      "environment": "development",
      "version": "1.0.0"
    },
    "Check": {
      "HTTP": "http://172.30.10.8:4001/health",
      "Interval": "10s",
      "Timeout": "2s",
      "DeregisterCriticalServiceAfter": "5m"
    }
  }'

curl --fail-with-body -X PUT \
  "$CONSUL_HTTP_ADDR/v1/agent/service/register" \
  -H "Content-Type: application/json" \
  -d '{
    "ID": "user-service-2",
    "Name": "user-service",
    "Address": "172.30.10.10",
    "Port": 3002,
    "Check": {
      "HTTP": "http://172.30.10.10:3002/health",
      "Interval": "10s"
    }
  }'

curl --fail-with-body -X PUT \
  "$CONSUL_HTTP_ADDR/v1/catalog/register" \
  -H "Content-Type: application/json" \
  -d '{
    "Node": "app-node-1",
    "Address": "172.30.10.10",
    "Service": {
      "ID": "user-service-1",
      "Service": "user-service",
      "Address": "172.30.10.10",
      "Port": 3001,
      "Tags": ["nodejs"]
    }
  }'

curl -X PUT "$CONSUL_HTTP_ADDR/v1/agent/reload"
curl -X PUT "$CONSUL_HTTP_ADDR/v1/agent/service/deregister/user-service-1"
curl -X PUT "$CONSUL_HTTP_ADDR/v1/agent/service/maintenance/user-service-1?enable=true&reason=deploy"
curl "$CONSUL_HTTP_ADDR/v1/agent/checks"
curl "$CONSUL_HTTP_ADDR/v1/agent/service/user-service-1"
curl "$CONSUL_HTTP_ADDR/v1/agent/services"

curl "$CONSUL_HTTP_ADDR/v1/catalog/datacenters"
curl "$CONSUL_HTTP_ADDR/v1/catalog/nodes"
curl "$CONSUL_HTTP_ADDR/v1/catalog/node/server-1"
curl "$CONSUL_HTTP_ADDR/v1/catalog/services"
curl "$CONSUL_HTTP_ADDR/v1/catalog/service/user-service"

curl "$CONSUL_HTTP_ADDR/v1/health/checks/user-service"
curl "$CONSUL_HTTP_ADDR/v1/health/node/consul-instance-1"
curl "$CONSUL_HTTP_ADDR/v1/health/service/user-service?near=_agent"
curl "$CONSUL_HTTP_ADDR/v1/health/service/user-service?passing=true"
curl "$CONSUL_HTTP_ADDR/v1/health/service/user-service?passing=true&tag=primary"
curl "$CONSUL_HTTP_ADDR/v1/health/service/user-service"
curl "$CONSUL_HTTP_ADDR/v1/health/state/critical"
