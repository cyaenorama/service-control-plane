#!/usr/bin/env bash
# Enable etcd authentication for APISIX.
#
# Creates (or updates) inside the running `etcd` service:
#   root   - superuser with the `root` role (needed for `auth enable`)
#   apisix - user + role with readwrite on the /apisix key prefix (used by APISIX)
# then enables auth. Passwords come from .env.
#
# Idempotent: safe to re-run, and a re-run with nothing to do writes nothing.
# That matters: every write to etcd's auth store (user, role, permission,
# password) invalidates all issued auth tokens, and a running APISIX 3.21 does
# not log in again -- its config watch loops on "invalid auth token" and the
# gateway keeps serving stale config until it is restarted. So the apisix
# password is only reset when a login with the .env value fails (rotation),
# and the last line says whether anything changed ("etcd auth changed: yes"),
# which up.sh uses to restart APISIX.
# The root password in .env must match etcd once auth is on; rotate it
# manually with `etcdctl user passwd root`.
#
# Requires the etcd service to be up: docker compose -f docker-compose-apisix.yaml up -d etcd
# Honours COMPOSE_PROJECT_NAME to target a differently named project.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMPOSE=(docker compose --project-directory "$ROOT_DIR" -f "$ROOT_DIR/docker-compose-apisix.yaml")
APISIX_PREFIX="/apisix"

if [[ ! -f "$ROOT_DIR/.env" ]]; then
    echo "error: $ROOT_DIR/.env not found (copy .env.example and fill it in)" >&2
    exit 1
fi
set -a
# shellcheck disable=SC1091
. "$ROOT_DIR/.env"
set +a
: "${ETCD_ROOT_PASSWORD:?must be set in .env}"
: "${ETCD_APISIX_PASSWORD:?must be set in .env}"

# etcdctl runs inside the etcd container. Credentials are handed over as
# environment variables of this process (`-e NAME` without a value), and new
# passwords via stdin, so no secret appears on a command line.
# The etcd container sets ETCDCTL_USER/PASSWORD for its healthcheck; empty
# values override them so these calls really are anonymous (etcdctl warns about
# the empty variables; that line is filtered out).
ctl_anon() {
    "${COMPOSE[@]}" exec -T -e ETCDCTL_USER= -e ETCDCTL_PASSWORD= etcd /usr/local/bin/etcdctl "$@" \
        2> >(grep -v 'unrecognized environment variable' >&2)
}
ctl_root() {
    ETCDCTL_USER=root ETCDCTL_PASSWORD="$ETCD_ROOT_PASSWORD" \
        "${COMPOSE[@]}" exec -T -e ETCDCTL_USER -e ETCDCTL_PASSWORD etcd /usr/local/bin/etcdctl "$@"
}
ctl_apisix() {
    ETCDCTL_USER=apisix ETCDCTL_PASSWORD="$ETCD_APISIX_PASSWORD" \
        "${COMPOSE[@]}" exec -T -e ETCDCTL_USER -e ETCDCTL_PASSWORD etcd /usr/local/bin/etcdctl "$@"
}

if ! grep -qx etcd <<<"$("${COMPOSE[@]}" ps --status running --services 2>/dev/null)"; then
    echo "error: etcd service is not running (docker compose -f docker-compose-apisix.yaml up -d etcd)" >&2
    exit 1
fi

if grep -q 'Authentication Status: true' <<<"$(ctl_anon auth status 2>/dev/null)"; then
    auth_enabled=true
    ctl=ctl_root
    if ! ctl_root user get root >/dev/null 2>&1; then
        echo "error: auth is enabled but root login with ETCD_ROOT_PASSWORD from .env failed" >&2
        exit 1
    fi
else
    auth_enabled=false
    ctl=ctl_anon
fi
echo "etcd auth currently enabled: $auth_enabled"

changed=no

# ensure_user NAME PASSWORD [LOGIN_CHECK]: create the user, or reset its
# password if it exists -- unless auth is on and LOGIN_CHECK (a command that
# logs in as the user with PASSWORD) succeeds, i.e. the password is current.
ensure_user() {
    local name=$1 password=$2 login_check=${3:-}
    if $ctl user get "$name" >/dev/null 2>&1; then
        if [[ $auth_enabled == true && -n $login_check ]] && $login_check >/dev/null 2>&1; then
            echo "user $name: password unchanged"
            return
        fi
        printf '%s\n' "$password" | $ctl user passwd "$name" --interactive=false >/dev/null
        echo "user $name: password updated"
    else
        printf '%s\n' "$password" | $ctl user add "$name" --interactive=false >/dev/null
        echo "user $name: created"
    fi
    changed=yes
}

# ensure_role NAME: create the role if missing.
ensure_role() {
    local name=$1
    if $ctl role get "$name" >/dev/null 2>&1; then
        echo "role $name: exists"
    else
        $ctl role add "$name" >/dev/null
        echo "role $name: created"
        changed=yes
    fi
}

# grant_role USER ROLE: no-op if the user already has the role.
grant_role() {
    local user=$1 role=$2
    if grep -qE "^Roles:.*\b${role}\b" <<<"$($ctl user get "$user")"; then
        echo "user $user: already has role $role"
    else
        $ctl user grant-role "$user" "$role" >/dev/null
        echo "user $user: granted role $role"
        changed=yes
    fi
}

# root keeps its password once auth is on (we are logged in with it).
if [[ $auth_enabled == false ]]; then
    ensure_user root "$ETCD_ROOT_PASSWORD"
fi
ensure_role root
grant_role root root

ensure_role apisix
# `role get` lists the prefix once under "KV Read" and once under "KV Write".
if [[ $(grep -c "(prefix $APISIX_PREFIX)\$" <<<"$($ctl role get apisix)") -eq 2 ]]; then
    echo "role apisix: has readwrite on prefix $APISIX_PREFIX"
else
    $ctl role grant-permission apisix --prefix=true readwrite "$APISIX_PREFIX" >/dev/null
    echo "role apisix: granted readwrite on prefix $APISIX_PREFIX"
    changed=yes
fi
apisix_login() { ctl_apisix get "$APISIX_PREFIX" --prefix --keys-only --limit=1; }
ensure_user apisix "$ETCD_APISIX_PASSWORD" apisix_login
grant_role apisix apisix

if [[ $auth_enabled == false ]]; then
    ctl_anon auth enable >/dev/null
    echo "auth: enabled"
    changed=yes
fi

# Verify: apisix can read its prefix, anonymous access is refused.
ctl_apisix get "$APISIX_PREFIX" --prefix --keys-only --limit=1 >/dev/null
if ctl_anon get "$APISIX_PREFIX" --prefix --keys-only --limit=1 >/dev/null 2>&1; then
    echo "error: anonymous read still allowed" >&2
    exit 1
fi
echo "verified: apisix user can read $APISIX_PREFIX, anonymous access denied"
echo "etcd auth changed: $changed"
