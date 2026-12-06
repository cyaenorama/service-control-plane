#!/bin/bash

ADMIN_API="http://localhost:9180/apisix/admin"
# Admin key from the repo's .env (template: .env.example).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
set -a
# shellcheck disable=SC1091
. "$SCRIPT_DIR/../.env"
set +a
API_KEY="${APISIX_ADMIN_KEY:?APISIX_ADMIN_KEY not set in .env}"

curl -X PUT "$ADMIN_API/upstreams/jsonplaceholder-service-upstream" \
  -H "Content-Type: application/json" \
  -H "x-api-key: $API_KEY" \
  -d '{
    "type": "roundrobin",
    "nodes": {
      "jsonplaceholder.typicode.com:443": 1
    },
    "pass_host": "node",
    "scheme": "https",
    "timeout": {
      "connect": 3,
      "send": 10,
      "read": 30
    },
    "retries": 0
  }' | jq .

curl -X PUT "$ADMIN_API/services/jsonplaceholder-service" \
  -H "Content-Type: application/json" \
  -H "x-api-key: $API_KEY" \
  -d '{
    "upstream_id": "jsonplaceholder-service-upstream",
    "name": "jsonplaceholder-service"
  }' | jq .

curl -X PUT "$ADMIN_API/routes/jsonplaceholder-service-route" \
  -H "Content-Type: application/json" \
  -H "x-api-key: $API_KEY" \
  -d '{
    "service_id": "jsonplaceholder-service",
    "name": "jsonplaceholder-service-route",
    "methods": ["HEAD","OPTIONS","GET","POST","PUT","PATCH","DELETE"],
    "uris": [
      "/jsonplaceholder-service",
      "/jsonplaceholder-service/*"
    ],
    "plugins": {
      "proxy-rewrite": {
        "regex_uri": [
          "^/jsonplaceholder-service/?(.*)$",
          "/$1"
        ]
      }
    }
  }' | jq .
