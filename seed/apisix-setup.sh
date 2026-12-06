#!/bin/bash

ADMIN_API="http://localhost:9180/apisix/admin"
# Admin key from the repo's .env (template: .env.example).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
set -a
# shellcheck disable=SC1091
. "$SCRIPT_DIR/../.env"
set +a
API_KEY="${APISIX_ADMIN_KEY:?APISIX_ADMIN_KEY not set in .env}"

curl -X PUT "$ADMIN_API/upstreams/authnz-service-upstream" \
  -H "Content-Type: application/json" \
  -H "x-api-key: $API_KEY" \
  -d '{
    "type": "roundrobin",
    "nodes": {
      "192.168.0.107:5001": 1
    },
    "pass_host": "node",
    "scheme": "http"
  }' | jq .

curl -X PUT "$ADMIN_API/services/authnz-service" \
  -H "Content-Type: application/json" \
  -H "x-api-key: $API_KEY" \
  -d '{
    "upstream_id": "authnz-service-upstream",
    "name": "authnz-service"
  }' | jq .

curl -X PUT "$ADMIN_API/routes/authnz-service-route" \
  -H "Content-Type: application/json" \
  -H "x-api-key: $API_KEY" \
  -d '{
    "service_id": "authnz-service",
    "name": "authnz-service-route",
    "methods": ["HEAD","OPTIONS","GET","POST"],
    "uris": [
      "/authnz-service",
      "/authnz-service/*"
    ],
    "plugins": {
      "proxy-rewrite": {
        "regex_uri": [
          "^/authnz-service/?(.*)$",
          "/$1"
        ]
      }
    }
  }' | jq .

# ------------------------------------------------------------------------------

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

# ------------------------------------------------------------------------------

curl -X PUT "$ADMIN_API/upstreams/geolocation-service-upstream" \
  -H "Content-Type: application/json" \
  -H "x-api-key: $API_KEY" \
  -d '{
    "type": "roundrobin",
    "nodes": {
      "192.168.0.107:4001": 1
    },
    "pass_host": "node",
    "scheme": "http"
  }' | jq .

curl -X PUT "$ADMIN_API/services/geolocation-service" \
  -H "Content-Type: application/json" \
  -H "x-api-key: $API_KEY" \
  -d '{
    "upstream_id": "geolocation-service-upstream",
    "name": "geolocation-service"
  }' | jq .
# curl -X PUT "$ADMIN_API/services/geolocation-service" \
#   -H "Content-Type: application/json" \
#   -H "x-api-key: $API_KEY" \
#   -d '{
#     "upstream_id": "geolocation-upstream",
#     "name": "geolocation-service",
#     "plugins": {
#       "key-auth": {
#         "header": "x-api-key"
#       }
#     }
#   }' | jq .

# curl -X PUT "$ADMIN_API/routes/geolocation-service-route" \
#   -H "Content-Type: application/json" \
#   -H "x-api-key: $API_KEY" \
#   -d '{
#     "service_id": "geolocation-service",
#     "name": "geolocation-service-route",
#     "methods": ["HEAD","OPTIONS","GET","POST","PUT","PATCH","DELETE"],
#     "uris": [
#       "/geolocation-service",
#       "/geolocation-service/*"
#     ],
#     "plugins": {
#       "proxy-rewrite": {
#         "regex_uri": [
#           "^/geolocation-service/?(.*)$",
#           "/$1"
#         ]
#       }
#     }
#   }' | jq .
curl -X PUT "$ADMIN_API/routes/geolocation-service-route" \
  -H "Content-Type: application/json" \
  -H "x-api-key: $API_KEY" \
  -d '{
    "service_id": "geolocation-service",
    "name": "geolocation-service-route",
    "methods": ["HEAD","OPTIONS","GET","POST","PUT","PATCH","DELETE"],
    "uris": [
      "/geolocation-service",
      "/geolocation-service/*"
    ],
    "plugins": {
      "proxy-rewrite": {
        "regex_uri": [
          "^/geolocation-service/?(.*)$",
          "/$1"
        ]
      },
      "forward-auth": {
        "uri": "http://127.0.0.1:9080/authnz-service/auth/validate",
        "request_headers": ["authorization", "x-api-key"],
        "upstream_headers": ["x-user-id"],
        "client_headers": ["x-forward-auth"]
      }
    }
  }' | jq .

# curl -X PUT "$ADMIN_API/consumers/geolocation-service-consumer" \
#   -H "Content-Type: application/json" \
#   -H "x-api-key: $API_KEY" \
#   -d '{
#     "username": "geolocation-service-consumer",
#     "plugins": {
#       "key-auth": {
#         "key": "geolocation-service-secret-key-123"
#       }
#     }
#   }' | jq .

# curl -X PATCH "$ADMIN_API/services/geolocation-service" \
#   -H "Content-Type: application/json" \
#   -H "x-api-key: $API_KEY" \
#   -d '{
#     "plugins": {
#       "consumer-restriction": {
#         "type": "consumer_name",
#         "whitelist": [
#           "geolocation-service-consumer"
#         ]
#       }
#     }
#   }' | jq .

# ------------------------------------------------------------------------------

# curl -X POST http://172.21.0.4:8080/realms/apisix/protocol/openid-connect/token \
#   -d "grant_type=client_credentials" \
#   -d "client_id=apisix-client" \
#   -d "client_secret=PvOWVVanOPUH3XhOUGSN73SwF8HDsjQ1" | jq .

# curl -X PATCH "http://localhost:9180/apisix/admin/routes/posts-detail-route" \
#   -H "Content-Type: application/json" \
#   -H "x-api-key: $API_KEY" \
#   -d '{
#     "plugins": {
#       "openid-connect": {
#         "bearer_only": true,
#         "use_jwks": true,
#         "client_id": "apisix-client",
#         "client_secret": "PvOWVVanOPUH3XhOUGSN73SwF8HDsjQ1",
#         "discovery": "http://172.21.0.4:8080/realms/apisix/.well-known/openid-configuration"
#       }
#     }
#   }' | jq .
