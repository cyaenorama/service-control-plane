#!/usr/bin/env bash
# Bring up the whole stack, in dependency order:
#
#   1. .env          create it with random secrets if missing; refuse placeholders
#   2. scp-net       shared Docker network (external in both compose files)
#   3. Consul        start, then create ACL policies/tokens (init-consul-acl.sh)
#   4. etcd          start, then enable auth (init-etcd-auth.sh)
#   5. APISIX        start once etcd auth exists, so it logs in as `apisix` from the start
#
# Idempotent: safe to re-run on a running stack (containers are left alone if
# unchanged; the init scripts only fix drift).
#
# Optional env:
#   CONSUL_PROJECT / APISIX_PROJECT   compose project names (default: consul / apisix),
#                                     e.g. to try changes in a throwaway project
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONSUL_PROJECT="${CONSUL_PROJECT:-consul}"
APISIX_PROJECT="${APISIX_PROJECT:-apisix}"
NETWORK=scp-net

consul_compose() {
    docker compose --project-directory "$ROOT_DIR" -p "$CONSUL_PROJECT" \
        -f "$ROOT_DIR/docker-compose-consul.yaml" "$@"
}
apisix_compose() {
    docker compose --project-directory "$ROOT_DIR" -p "$APISIX_PROJECT" \
        -f "$ROOT_DIR/docker-compose-apisix.yaml" "$@"
}
step() { printf '\n==> %s\n' "$*"; }

# --- 1. .env ----------------------------------------------------------------
step ".env"
if [[ ! -f "$ROOT_DIR/.env" ]]; then
    command -v openssl >/dev/null || { echo "error: openssl is needed to generate .env" >&2; exit 1; }
    umask 077
    while IFS= read -r line; do
        case "$line" in
            CONSUL_*_TOKEN=*) printf '%s=%s\n' "${line%%=*}" "$(cat /proc/sys/kernel/random/uuid)" ;;
            APISIX_*_KEY=* | ETCD_*_PASSWORD=*) printf '%s=%s\n' "${line%%=*}" "$(openssl rand -hex 16)" ;;
            *) printf '%s\n' "$line" ;;
        esac
    done < "$ROOT_DIR/.env.example" > "$ROOT_DIR/.env"
    echo "created .env with random secrets (mode 600) — keep it, it is not in git"
else
    echo ".env exists"
fi
if grep -qE '=(change-me|00000000-0000-0000-0000-)' "$ROOT_DIR/.env"; then
    echo "error: .env still contains placeholder values from .env.example" >&2
    exit 1
fi

# --- 2. network -------------------------------------------------------------
step "network $NETWORK"
if docker network inspect "$NETWORK" >/dev/null 2>&1; then
    echo "exists"
else
    docker network create "$NETWORK" >/dev/null
    echo "created"
fi

# --- 3. Consul --------------------------------------------------------------
step "Consul (project $CONSUL_PROJECT)"
consul_compose up -d --wait consul
COMPOSE_PROJECT_NAME="$CONSUL_PROJECT" "$ROOT_DIR/scripts/init-consul-acl.sh"

# --- 4. etcd ----------------------------------------------------------------
step "etcd (project $APISIX_PROJECT)"
# If etcd already runs, sync the passwords from .env first: its healthcheck
# logs in with ETCD_APISIX_PASSWORD, so recreating it with a changed password
# before etcd knows that password would leave it unhealthy.
if grep -qx etcd <<<"$(apisix_compose ps --status running --services 2>/dev/null)"; then
    COMPOSE_PROJECT_NAME="$APISIX_PROJECT" "$ROOT_DIR/scripts/init-etcd-auth.sh"
    # A health status of "unhealthy" (e.g. from an earlier failed rotation)
    # only clears at the next check, and `up --wait` gives up on it at once.
    if [[ $(apisix_compose ps etcd --format '{{.Health}}') == unhealthy ]]; then
        apisix_compose restart etcd
    fi
fi
apisix_compose up -d --wait etcd
COMPOSE_PROJECT_NAME="$APISIX_PROJECT" "$ROOT_DIR/scripts/init-etcd-auth.sh"

# --- 5. APISIX --------------------------------------------------------------
step "APISIX (project $APISIX_PROJECT)"
apisix_compose up -d --wait apisix

step "ready"
cat <<EOF
  Gateway        http://localhost:9080   https://localhost:9443
  Admin API      http://127.0.0.1:9180/apisix/admin   (header X-API-KEY: \$APISIX_ADMIN_KEY)
  Dashboard      http://127.0.0.1:9180/ui/            (same key)
  Consul UI      http://127.0.0.1:8500/ui/            (log in with \$CONSUL_MGMT_TOKEN)
  Metrics        http://127.0.0.1:9091/apisix/prometheus/metrics
  Secrets        $ROOT_DIR/.env
EOF
