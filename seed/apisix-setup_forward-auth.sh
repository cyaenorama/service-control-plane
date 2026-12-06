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
        "uri": "http://172.30.10.8:4001/auth/validate",
        "request_headers": ["X-API-Key", "Authorization"]
      },
      "async-http-logger": {
        "uri": "https://38271a3b5c9d4881bd324e91a6aa7dfa.api.mockbin.io",
        "include_req_headers": true,
        "include_resp_headers": true,
        "include_req_body": true,
        "include_resp_body": true
      }
    }
  }' | jq .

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
#       },
#       "forward-auth": {
#         "uri": "http://127.0.0.1:9080/authnz-service/auth/validate",
#         "request_headers": ["Authorization", "X-API-Key"],
#         "upstream_headers": ["X-Resource-Id"],
#         "client_headers": ["X-Forward-Auth"]
#       },
#       "http-logger": {
#         "uri": "https://3a1e6e3c43bb4a55992b92a413db59c3.api.mockbin.io",
#         "include_req_body": true,
#         "include_resp_body": true
#       },
#       "usage-logger": {
#         "uri": "https://3a1e6e3c43bb4a55992b92a413db59c3.api.mockbin.io",
#         "include_req_body": true,
#         "include_resp_body": true
#       }
#     }
#   }' | jq .

# ------------------------------------------------------------------------------

# curl -X PUT "$ADMIN_API/routes/readme" \
#   -H "Content-Type: application/json" \
#   -H "x-api-key: $API_KEY" \
#   -d '{
#       "name":"Readme",
#       "desc":"Route for readme.md file",
#       "uri":"/readme.md",
#       "plugins":{
#           "file-proxy":{
#             "path":"/opt/apisix/conf/readme.md"
#           }
#       }
#     }' | jq .
