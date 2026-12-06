#!/usr/bin/env bash
# Bring up the whole stack, in dependency order:
#
#   1. .env          create it with random secrets if missing, add keys that are new in
#                    .env.example to an existing one; refuse placeholders
#   2. scp-net       shared Docker network (external in all compose files)
#   3. Consul        start, then create ACL policies/tokens (init-consul-acl.sh)
#   4. etcd          start, then enable auth (init-etcd-auth.sh)
#   5. auth stack    Keycloak + authnz-service (built from ./authnz-service), then
#                    realm and clients (init-keycloak.sh)
#   6. APISIX        start once etcd auth exists, so it logs in as `apisix` from the start;
#                    then default-deny global rule + auth plugin configs
#                    (init-apisix-security.sh)
#
# Idempotent: safe to re-run on a running stack (containers are left alone if
# unchanged; the init scripts only fix drift).
#
# Optional env:
#   CONSUL_PROJECT / APISIX_PROJECT / AUTH_PROJECT
#                                     compose project names (default: consul / apisix / auth),
#                                     e.g. to try changes in a throwaway project
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONSUL_PROJECT="${CONSUL_PROJECT:-consul}"
APISIX_PROJECT="${APISIX_PROJECT:-apisix}"
AUTH_PROJECT="${AUTH_PROJECT:-auth}"
NETWORK=scp-net

consul_compose() {
    docker compose --project-directory "$ROOT_DIR" -p "$CONSUL_PROJECT" \
        -f "$ROOT_DIR/docker-compose-consul.yaml" "$@"
}
apisix_compose() {
    docker compose --project-directory "$ROOT_DIR" -p "$APISIX_PROJECT" \
        -f "$ROOT_DIR/docker-compose-apisix.yaml" "$@"
}
auth_compose() {
    docker compose --project-directory "$ROOT_DIR" -p "$AUTH_PROJECT" \
        -f "$ROOT_DIR/docker-compose-auth.yaml" "$@"
}
step() { printf '\n==> %s\n' "$*"; }

# --- 1. .env ----------------------------------------------------------------
step ".env"
# One line of .env.example -> the line for .env, with a fresh random value for secrets.
env_line() {
    case "$1" in
        CONSUL_*_TOKEN=*) printf '%s=%s\n' "${1%%=*}" "$(cat /proc/sys/kernel/random/uuid)" ;;
        APISIX_*_KEY=* | ETCD_*_PASSWORD=* | KEYCLOAK_*_PASSWORD=* | KEYCLOAK_*_SECRET=* | AUTHNZ_*_API_KEY=*)
            printf '%s=%s\n' "${1%%=*}" "$(openssl rand -hex 16)" ;;
        *) printf '%s\n' "$1" ;;
    esac
}
command -v openssl >/dev/null || { echo "error: openssl is needed to generate secrets" >&2; exit 1; }
umask 077
if [[ ! -f "$ROOT_DIR/.env" ]]; then
    while IFS= read -r line; do
        env_line "$line"
    done < "$ROOT_DIR/.env.example" > "$ROOT_DIR/.env"
    echo "created .env with random secrets (mode 600) — keep it, it is not in git"
else
    echo ".env exists"
    # Keys added to .env.example since .env was created get appended.
    missing=()
    while IFS= read -r line; do
        [[ $line =~ ^([A-Z_][A-Z0-9_]*)= ]] || continue
        grep -q "^${BASH_REMATCH[1]}=" "$ROOT_DIR/.env" || missing+=("$line")
    done < "$ROOT_DIR/.env.example"
    if (( ${#missing[@]} )); then
        printf '\n# Added by scripts/up.sh on %s (new in .env.example)\n' "$(date +%F)" >> "$ROOT_DIR/.env"
        for line in "${missing[@]}"; do
            env_line "$line" >> "$ROOT_DIR/.env"
            echo "added ${line%%=*} to .env"
        done
    fi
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
# Any write to etcd's auth store invalidates APISIX's etcd token, and a running
# APISIX 3.21 does not log in again (its config watch loops on "invalid auth
# token"). init-etcd-auth.sh writes only when something must change and says
# so; APISIX is then restarted in step 6.
etcd_auth_changed=no
init_etcd_auth() {
    local out
    out="$(COMPOSE_PROJECT_NAME="$APISIX_PROJECT" "$ROOT_DIR/scripts/init-etcd-auth.sh")"
    printf '%s\n' "$out"
    if grep -qx 'etcd auth changed: yes' <<<"$out"; then
        etcd_auth_changed=yes
    fi
}
apisix_was_running=no
if grep -qx apisix <<<"$(apisix_compose ps --status running --services 2>/dev/null)"; then
    apisix_was_running=yes
fi
# If etcd already runs, sync the passwords from .env first: its healthcheck
# logs in with ETCD_APISIX_PASSWORD, so recreating it with a changed password
# before etcd knows that password would leave it unhealthy.
if grep -qx etcd <<<"$(apisix_compose ps --status running --services 2>/dev/null)"; then
    init_etcd_auth
    # A health status of "unhealthy" (e.g. from an earlier failed rotation)
    # only clears at the next check, and `up --wait` gives up on it at once.
    if [[ $(apisix_compose ps etcd --format '{{.Health}}') == unhealthy ]]; then
        apisix_compose restart etcd
    fi
fi
apisix_compose up -d --wait etcd
init_etcd_auth

# --- 5. auth stack ----------------------------------------------------------
step "auth stack (project $AUTH_PROJECT)"
auth_compose up -d --build --wait
"$ROOT_DIR/scripts/init-keycloak.sh"

# --- 6. APISIX --------------------------------------------------------------
step "APISIX (project $APISIX_PROJECT)"
apisix_compose up -d --wait apisix
if [[ $etcd_auth_changed == yes && $apisix_was_running == yes ]]; then
    echo "etcd auth changed while APISIX was running: restarting APISIX so it logs in again"
    apisix_compose restart apisix
    apisix_compose up -d --wait apisix
fi
"$ROOT_DIR/scripts/init-apisix-security.sh"

step "ready"
cat <<EOF
  Gateway        http://localhost:9080   https://localhost:9443
  Admin API      http://127.0.0.1:9180/apisix/admin   (header X-API-KEY: \$APISIX_ADMIN_KEY)
  Dashboard      http://127.0.0.1:9180/ui/            (same key)
  Consul UI      http://127.0.0.1:8500/ui/            (log in with \$CONSUL_MGMT_TOKEN)
  Keycloak       http://127.0.0.1:8180/admin/         (admin / \$KEYCLOAK_ADMIN_PASSWORD; realm "scp")
  Metrics        http://127.0.0.1:9091/apisix/prometheus/metrics
  Secrets        $ROOT_DIR/.env
EOF
