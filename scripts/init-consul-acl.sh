#!/usr/bin/env bash
# Single-quoted sh -c bodies are expanded by the container shell on purpose.
# shellcheck disable=SC2016
# Create the Consul ACL policies and tokens this stack uses.
#
#   policy             token (secret from .env)   used by
#   consul-agent       CONSUL_AGENT_TOKEN         the Consul server itself (node registration)
#   apisix-discovery   CONSUL_APISIX_TOKEN        APISIX consul discovery (read-only)
#   service-registrar  CONSUL_REGISTRAR_TOKEN     seed/consul-seed.sh, self-registering services
#                                                 (service + node write, for external-node catalog registration)
#
# The ACL system itself is bootstrapped by Consul from CONSUL_MGMT_TOKEN
# (acl.tokens.initial_management), which this script uses to authenticate.
#
# Idempotent: safe to re-run. Policies are reset to the rules below and each
# token is (re)linked to exactly its policy. Tokens are looked up by their
# secret from .env; changing a secret in .env creates a new token (delete the
# old one in the UI or with `consul acl token delete`).
#
# Requires the consul service to be up: docker compose -f docker-compose-consul.yaml up -d consul
# Honours COMPOSE_PROJECT_NAME to target a differently named project.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMPOSE=(docker compose --project-directory "$ROOT_DIR" -f "$ROOT_DIR/docker-compose-consul.yaml")

if [[ ! -f "$ROOT_DIR/.env" ]]; then
    echo "error: $ROOT_DIR/.env not found (copy .env.example and fill it in)" >&2
    exit 1
fi
set -a
# shellcheck disable=SC1091
. "$ROOT_DIR/.env"
set +a
: "${CONSUL_MGMT_TOKEN:?must be set in .env}"
: "${CONSUL_AGENT_TOKEN:?must be set in .env}"
: "${CONSUL_APISIX_TOKEN:?must be set in .env}"
: "${CONSUL_REGISTRAR_TOKEN:?must be set in .env}"
NODE_NAME="${CONSUL_NODE_NAME:-consul-server-1}"

# Secrets reach the container as environment variables of this process
# (`-e NAME` without a value) and are expanded by the container shell, so no
# secret appears on a host command line.
export CONSUL_HTTP_TOKEN="$CONSUL_MGMT_TOKEN"
cexec() {
    "${COMPOSE[@]}" exec -T -e CONSUL_HTTP_TOKEN "$@"
}
consul_cli() {
    cexec consul consul "$@"
}

if ! grep -qx consul <<<"$("${COMPOSE[@]}" ps --status running --services 2>/dev/null)"; then
    echo "error: consul service is not running (docker compose -f docker-compose-consul.yaml up -d consul)" >&2
    exit 1
fi

# The management token only works once a leader is elected and ACLs are bootstrapped.
for i in $(seq 1 60); do
    if consul_cli acl token read -self >/dev/null 2>&1; then
        break
    fi
    if [[ $i -eq 60 ]]; then
        echo "error: CONSUL_MGMT_TOKEN not accepted after 60s (wrong token, or data volume bootstrapped with another one?)" >&2
        exit 1
    fi
    sleep 1
done
echo "consul ACLs ready"

# ensure_policy NAME DESCRIPTION RULES
ensure_policy() {
    local name=$1 description=$2 rules=$3
    if consul_cli acl policy read -name "$name" >/dev/null 2>&1; then
        printf '%s\n' "$rules" | consul_cli acl policy update -name "$name" \
            -description "$description" -rules=- >/dev/null
        echo "policy $name: updated"
    else
        printf '%s\n' "$rules" | consul_cli acl policy create -name "$name" \
            -description "$description" -rules=- >/dev/null
        echo "policy $name: created"
    fi
}

# ensure_token SECRET_VAR DESCRIPTION POLICY
# SECRET_VAR is the name of the .env variable holding the token's secret ID.
ensure_token() {
    local secret_var=$1 description=$2 policy=$3
    local accessor
    export TOKEN_SECRET="${!secret_var}"
    # A token can always read itself, so this finds it by its secret.
    accessor=$(cexec -e TOKEN_SECRET consul sh -c \
        'CONSUL_HTTP_TOKEN="$TOKEN_SECRET" consul acl token read -self 2>/dev/null' \
        | awk '/^AccessorID:/ {print $2}') || true
    if [[ -n $accessor ]]; then
        consul_cli acl token update -accessor-id "$accessor" \
            -description "$description" -policy-name "$policy" >/dev/null
        echo "token $secret_var: updated (policy $policy)"
    else
        cexec -e TOKEN_SECRET consul sh -c \
            'consul acl token create -secret="$TOKEN_SECRET" -description="$1" -policy-name="$2"' \
            sh "$description" "$policy" >/dev/null
        echo "token $secret_var: created (policy $policy)"
    fi
    unset TOKEN_SECRET
}

ensure_policy consul-agent "Agent token for Consul server $NODE_NAME" "
node \"$NODE_NAME\" {
  policy = \"write\"
}
service_prefix \"\" {
  policy = \"read\"
}"

ensure_policy apisix-discovery "APISIX consul discovery: read services and nodes" '
service_prefix "" {
  policy = "read"
}
node_prefix "" {
  policy = "read"
}'

# node write: services on remote hosts without a Consul agent are registered
# through /v1/catalog/register on an external node, which needs node:write.
ensure_policy service-registrar "Register/deregister services and external nodes (seed scripts, self-registering services)" '
service_prefix "" {
  policy = "write"
}
node_prefix "" {
  policy = "write"
}'

ensure_token CONSUL_AGENT_TOKEN "Agent token for $NODE_NAME" consul-agent
ensure_token CONSUL_APISIX_TOKEN "APISIX consul discovery" apisix-discovery
ensure_token CONSUL_REGISTRAR_TOKEN "Service registration" service-registrar

# Verify: anonymous sees no services, the APISIX token can list them.
# (The built-in "consul" service is always registered on a server.)
anon=$("${COMPOSE[@]}" exec -T consul curl -sS http://127.0.0.1:8500/v1/catalog/services)
if [[ $anon != "{}" ]]; then
    echo "error: anonymous catalog read returned $anon (expected {})" >&2
    exit 1
fi
export TOKEN_SECRET="$CONSUL_APISIX_TOKEN"
services=$(cexec -e TOKEN_SECRET consul sh -c \
    'curl -fsS -H "X-Consul-Token: $TOKEN_SECRET" http://127.0.0.1:8500/v1/catalog/services') || services=""
if ! grep -q '"consul"' <<<"$services"; then
    echo "error: APISIX token cannot list services" >&2
    exit 1
fi
unset TOKEN_SECRET
echo "verified: anonymous catalog access denied, APISIX token can list services"
