# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

Infrastructure-as-config for an API gateway control plane: **Apache APISIX 3.21** (config in **etcd 3.7**), **Consul 2.1** for service discovery, and an auth stack (**Keycloak 26** + **authnz-service**, a small Node.js forward-auth service in `authnz-service/`), run with Docker Compose. The code is four custom APISIX Lua plugins (three loggers, `auth-guard`) and authnz-service (`node:test` suite: `cd authnz-service && npm test`).

Ongoing fix/hardening work is tracked in [PLANS.md](PLANS.md) (issues + rationale) and [TASKS.md](TASKS.md) (ordered checklist with issue numbers). Check them before changing compose, config or plugins, and tick tasks off as they are completed.

## Commands

```bash
# Start everything in order (creates .env + scp-net if missing, runs both init scripts); idempotent
./scripts/up.sh
# Same flow in throwaway projects, to try changes without touching the real stack
# (host ports are fixed, so the real stack must be stopped first)
CONSUL_PROJECT=scptestc APISIX_PROJECT=scptest AUTH_PROJECT=scptesta ./scripts/up.sh
docker compose -p scptest -f docker-compose-apisix.yaml down -v; docker compose -p scptesta -f docker-compose-auth.yaml down -v; docker compose -p scptestc -f docker-compose-consul.yaml down -v

# authnz-service tests (or inside node:24.23.0-alpine, see authnz-service/README.md)
(cd authnz-service && npm ci && npm test)

# Validate compose files (incl. env interpolation)
docker compose -f docker-compose-apisix.yaml config

# Pick up plugin code or config.yaml changes (config.yaml is read at startup)
docker compose -f docker-compose-apisix.yaml restart apisix
docker compose -f docker-compose-apisix.yaml logs -f apisix   # look for "failed to load plugin"

# Lua syntax check of a plugin inside the APISIX container
docker compose -f docker-compose-apisix.yaml exec apisix luajit -bl /opt/apisix/plugins/<name>.lua > /dev/null

# Readiness (container-local status API; image has no curl, use bash /dev/tcp)
docker compose -f docker-compose-apisix.yaml exec apisix bash -c 'exec 3<>/dev/tcp/127.0.0.1/7085; printf "GET /status/ready HTTP/1.0\r\n\r\n" >&3; cat <&3'

# Which plugins actually loaded (Control API, no auth)
curl -s localhost:9092/v1/schema | jq '.plugins | keys'

# What APISIX really rendered from config.yaml
docker compose -f docker-compose-apisix.yaml exec apisix cat /usr/local/apisix/conf/nginx.conf

# APISIX source for reference (built-in plugins, log-util, config schema)
docker compose -f docker-compose-apisix.yaml exec apisix ls /usr/local/apisix/apisix
```

etcd image is distroless (no shell): use `exec etcd /usr/local/bin/etcdctl ...` directly. Once auth is on (`scripts/init-etcd-auth.sh`, idempotent, needs `.env`), pass credentials as env, not argv: `ETCDCTL_USER=root ETCDCTL_PASSWORD=… docker compose … exec -T -e ETCDCTL_USER -e ETCDCTL_PASSWORD etcd /usr/local/bin/etcdctl …`.

Secrets live in a gitignored `.env` (template `.env.example`); compose interpolates it, so run compose from the repo root. Both compose files use the external network `scp-net` (`docker network create scp-net` once).

Consul runs with ACLs (`default_policy = "deny"`): every API call, the UI and `consul` CLI commands need a token (`CONSUL_HTTP_TOKEN` / `X-Consul-Token`). `scripts/init-consul-acl.sh` (idempotent, needs `.env`) creates the policies/tokens: `consul-agent`, `apisix-discovery` (read), `service-registrar` (write). Per-node settings and the management/agent tokens reach Consul through `CONSUL_LOCAL_CONFIG` (written to `/consul/config/local.json` by the image entrypoint), not the HCL file. Consul DNS (8600) returns nothing to anonymous queries.

Order matters: Consul (+ ACL init) → etcd (+ auth init) → auth stack (+ `init-keycloak.sh`) → APISIX (+ `init-apisix-security.sh`). `up.sh` encodes it, including syncing etcd passwords *before* etcd is recreated (its healthcheck logs in with `ETCD_APISIX_PASSWORD`). Prefer extending `up.sh` over documenting manual steps. README.md is the user-facing guide (ports, secrets, registering services).

Routes/upstreams/services are created via the Admin API (`localhost:9180/apisix/admin`, header `x-api-key`); see `seed/*.sh` for examples and `postman_collection/` for Admin/Consul API requests. Consul services are registered via `seed/consul-seed.sh`.

## Architecture / things that span files

- **Custom plugin loading**: `apisix_custom_plugins/` is bind-mounted to `/opt/apisix/plugins` and `apisix.extra_lua_path: "/opt/?.lua"` makes them resolvable as `apisix.plugins.<name>`. A plugin only loads if it is also listed under `plugins:` in `apisix_conf/apisix.config.yaml` — that list **replaces** APISIX's default list, so anything not listed (e.g. `http-logger`, `redirect`, `log-rotate`) is disabled. The compose mount path must match the folder name (it currently still says `./custom_plugins`, see PLANS.md #1).
- **Plugins**: `async-http-logger` (priority 416) mirrors built-in `http-logger` (batch processor, retries, `plugin_metadata.max_pending_entries`), redacts credential headers (`redact_headers`) and captures the request body in the access phase. `sync-http-logger` (417) / `sync-redis-logger` (404) send one record per request from an `ngx.timer.at(0, …)` (cosockets aren't available in the log phase) — "sync" means unbatched, not blocking; a per-worker `max_inflight` cap drops entries beyond it (throttled warn). Keep priorities unique vs built-ins (`grep -r "priority =" /usr/local/apisix/apisix/plugins` in the image). Helpers in `apisix/utils/log-util.lua` such as `get_request_body` are `local`; `latency_details_in_ms` is exported but breaks on retried upstreams (`"0.01, 0.02"`). `core.request.get_body` is not usable in the log phase. No luacheck in the image: syntax-check with `luajit -bl`, and list globals with `luajit -bl file.lua | grep GGET`.
- **config.yaml pitfalls**: APISIX does not reject unknown keys, so wrong keys fail silently. Nginx-level settings (logs, access log format, client body size, upstream keepalive) belong under `nginx_config.*`; verify any change against the rendered `nginx.conf`. `${{VAR}}` substitutes env vars in config.yaml; only `APISIX_DEPLOYMENT_ETCD_HOST` is read natively. Do not set `apisix.dns_resolver` to public resolvers — it breaks resolving Docker service names like `etcd`. Per-upstream timeouts go on the upstream/route (`timeout`), there is no global setting.
- **Networking & discovery**: both compose files share the external network `scp-net`; APISIX reaches Consul as `consul:8500` with a read-only token (`discovery.consul` in config.yaml). Upstreams use `discovery_type: consul` + `service_name`. Services must register an **IP address** in Consul — APISIX does not resolve hostnames returned by discovery ("no host allowed" → 502). `/status/ready` also waits for discovery, so APISIX is unhealthy while Consul is down.
- **etcd config**: `etcd_conf/` is mounted at `/etc/etcd` and etcd runs with `--config-file=/etc/etcd/${ETCD_CONFIG_FILE}`. With `--config-file`, etcd ignores all other flags and `ETCD_*` env vars — every setting must go in the file (multi-node later = one file per member). Auth users/roles live in the data volume, not in the file.
- **Credentials**: all secrets come from `.env` → compose `environment:` → `${{VAR}}` in config.yaml (admin/viewer keys, etcd password, Consul token). `seed/*.sh` load `.env` themselves (APISIX key / Consul registrar token). `up.sh` appends keys that are new in `.env.example` to an existing `.env` (random values for secrets). The Postman collections still hard-code APISIX's old default admin key (now rejected) — update their variables by hand.
- **Logs**: in the APISIX image `logs/access.log` / `error.log` are symlinks to stdout/stderr — read them with `docker compose -f docker-compose-apisix.yaml logs apisix` (don't `tail` them inside the container; it blocks). Docker rotates them (`logging` in compose); never enable the `log-rotate` plugin, it would replace the symlinks with files. Access log lines are buffered (16 KB) and may show up late.

## Service access security (PLANS.md section G)

- **Default deny**: global rule `default-deny` runs `auth-guard` (custom, priority 2610) in the *access* phase. It checks `api_ctx.plugins` (route already merged with plugin_config + service) for an auth plugin; otherwise 403, unless the route has label `auth: public`. It checks configuration only — openid-connect already ran (rewrite phase), forward-auth runs right after (route access). Auth plugins with `_meta.disable` or `_meta.filter` don't count. Any new route needs `plugin_config_id: auth-oidc | auth-forward` (or another auth plugin), or it is 403.
- **`auth-oidc`** (openid-connect, `bearer_only` + `use_jwks`, no client secret): discovery/JWKS via `http://keycloak:8080` (back channel), but issuer must be `KEYCLOAK_PUBLIC_URL/realms/scp` — Keycloak runs with `KC_HOSTNAME=$KEYCLOAK_PUBLIC_URL` + `KC_HOSTNAME_BACKCHANNEL_DYNAMIC=true`, so tokens always carry the public issuer and clients must fetch tokens from that URL. Audience `scp-gateway` is required (audience mapper on each Keycloak client).
- **`auth-forward`** (forward-auth → `FORWARD_AUTH_URI`, default authnz-service): sends `X-Original-Path: $uri` (normalized) via `extra_headers`; authnz-service must use it, not `X-Forwarded-Uri` (raw `$request_uri`, `..` would allow cross-route policy bypass). `upstream_headers` makes APISIX drop client-sent `X-User-*`. Fails closed (403) when the service is down. Access-phase plugins with higher priority that respond themselves (e.g. `mocking`) bypass forward-auth — don't test forward-auth with `mocking` routes.
- `init-keycloak.sh` / `init-apisix-security.sh` are idempotent (admin REST / Admin API with fixed IDs; secrets via stdin, jq `env`, or `-H @<(printf …)`). Keycloak admin login uses `KEYCLOAK_ADMIN_PASSWORD`, which only seeds the bootstrap admin on first start.
- authnz-service: `clients.json` / `policies.json` are baked into the image (`up.sh` builds with `--build`); API keys stored as SHA-256 or read from env (`key_env`).

## Gotchas

- **etcd auth writes break a running APISIX**: any write to etcd's auth store (user/role/permission/password, even unchanged values) invalidates all auth tokens, and APISIX 3.21 does not re-authenticate — its watch loops on `invalid auth token` (hundreds of thousands of log lines) and it serves stale config. `init-etcd-auth.sh` therefore writes only when needed and prints `etcd auth changed: yes|no`; `up.sh` restarts APISIX when it changed. After any manual etcdctl auth change, restart APISIX.
- If `apisix_custom_plugins/` is deleted and recreated on the host (seen after branch switches), the container's bind mount goes stale (empty dir inside); `docker compose -f docker-compose-apisix.yaml up -d --force-recreate apisix`.

- Compose project name `apisix` was previously used by a stack in `../api-gateway/`; that stack and its volumes were removed on 2026-12-06 and this repo replaces it. `docker compose … down -v` deletes the etcd data (all routes and auth users) — confirm with the user before running it on the real project.
- Setup decisions (target env, upstream placement, undecided log sink, auth model being explored (OIDC vs forward-auth, PLANS.md section G), TLS and monitoring deferred) are recorded in PLANS.md → "Current & future setup"; respect them when proposing changes.
