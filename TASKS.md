# Tasks

Implementation checklist for [PLANS.md](PLANS.md). Numbers in brackets refer to the issue numbers there.
Order is the intended implementation order.

## 1. Secrets & networking groundwork
- [x] Add `.env.example` with `APISIX_ADMIN_KEY`, `APISIX_VIEWER_KEY`, `ETCD_ROOT_PASSWORD`, `ETCD_APISIX_PASSWORD`, `CONSUL_MGMT_TOKEN`, `CONSUL_APISIX_TOKEN`, `CONSUL_REGISTRAR_TOKEN`, plus HA-ready knobs with single-node defaults (`ETCD_CONFIG_FILE` — etcd ignores env when started with `--config-file`, so HA = one file per member; `CONSUL_BOOTSTRAP_EXPECT` / `CONSUL_RETRY_JOIN`). Local `.env` generated with random values (mode 600) [14, 25, 27]
- [x] `.gitignore`: add `.env`, remove unused `consul-data/`, `etcd-data/`, `apisix-log/` entries [23]
- [x] Both compose files join external network `scp-net`; remove `apisix-net` / `consul-net` [19]

## 2. etcd
- [x] Rewrite `etcd_conf/etcd.config.yaml` for containers (`/etcd-data`, `0.0.0.0` listen, `etcd` advertise/initial-cluster, `enable-pprof: false`, drop `enable-v2`, `proxy-*`, `discovery-*`, deprecated `max-snapshots`); member renamed `etcd-1`; file chosen via `ETCD_CONFIG_FILE` for later HA [3, 20, 27]
- [x] Mount it read-only; command → `etcd --config-file=…` [20]
- [x] Ports: drop `2380`, bind `2379` to `127.0.0.1` [18]
- [x] Healthcheck `etcdctl endpoint health` [22]
- [x] `scripts/init-etcd-auth.sh`: idempotent root user, `apisix` user/role with readwrite on `/apisix`, `auth enable` [16]

## 3. Consul
- [x] HCL: add `acl { enabled, default_policy = "deny", enable_token_persistence }` [17]
- [x] Compose: inject management + agent token, `node_name`, `bootstrap_expect` via `CONSUL_LOCAL_CONFIG`; remove CLI flags duplicated in HCL (they also loaded consul.hcl twice) [17, 21]
- [x] Ports: bind `8500` and `8600/udp` to `127.0.0.1` [18]
- [x] Healthcheck via `/v1/status/leader` (`consul members` needs an ACL token) [22]
- [x] `scripts/init-consul-acl.sh`: idempotent `apisix-discovery` policy (service/node read) + token with `-secret=$CONSUL_APISIX_TOKEN` [17]
- [x] Same script: `service-registrar` policy (service write, node read) + token `$CONSUL_REGISTRAR_TOKEN` for seed and self-registering services [25]
- [x] `bootstrap_expect` / `retry_join` / `node_name` from env, single-node defaults (`CONSUL_RETRY_JOIN` space-separated → `-retry-join` flags) [27]
- [x] Least-privilege agent token `CONSUL_AGENT_TOKEN` (policy `consul-agent`: write own node, read services) instead of reusing the management token [17]

## 4. APISIX compose
- [x] Plugin mount `./custom_plugins` → `./apisix_custom_plugins` [1]
- [x] Remove `APISIX_ADMIN_API_VERSION`, `APISIX_LOG_LEVEL`; pass secrets from `.env` [7, 14]
- [x] Ports: bind `9180`, `9091`, `9092` to `127.0.0.1`; keep `9080`, `9443` public [15, 18]
- [x] Healthcheck on status API `/status/ready` (added `apisix.status` 127.0.0.1:7085 to config.yaml; bash `/dev/tcp` since the image has no curl/wget); `depends_on: etcd: condition: service_healthy`. Note: readiness only reflects the initial config sync — losing etcd later keeps it 200 [22]

## 5. APISIX config (`apisix_conf/apisix.config.yaml`)
- [x] Move `logs.*` → `nginx_config.error_log_level`, `nginx_config.http.access_log`, `access_log_format` (+ `access_log_format_escape: json`); `request_id` now from `$apisix_request_id` (`$http_x_request_id` was empty unless the client sent the header) [4]
- [x] Move `upstream.keepalive_*` → `nginx_config.http.upstream.*`; `client_max_body_size` → `nginx_config.http` [4]
- [x] Delete ignored keys: `dns`, `cache`, `security`, `node_status`, `config_center`, top-level `enable_heartbeat` / `enable_reuseport`, `upstream.*_timeout`, `apisix.enable_heartbeat`, `etcd.keepalive`, `role_control_plane`, `role_data_plane` [5]
- [x] ~~Add `log-rotate` to `plugins`~~ → not enabled: the image symlinks `logs/access.log` / `error.log` to `/dev/stdout` / `/dev/stderr`, and log-rotate would replace those with real files. Rotation via Docker `logging` (json-file, 50m × 7) on the apisix service instead; `plugin_attr.log-rotate` removed [6]
- [x] Fix misplaced comment on `extra_lua_path` [7]
- [x] Admin keys → `${{APISIX_ADMIN_KEY}}` / `${{APISIX_VIEWER_KEY}}`; `allow_admin` → loopback + private ranges [14, 15]
- [x] `deployment.etcd.user` / `password` from env [16]
- [x] Enable `discovery.consul` → `http://consul:8500`, `token: ${{CONSUL_APISIX_TOKEN}}`, remove `8600` and hard-coded IP. Tested end to end: route with `discovery_type: consul` proxies [2, 17, 19]
- [x] Found while testing: etcd healthcheck failed once auth was on (etcd 3.7 rejects anonymous calls with "user name is empty") → etcd container gets `ETCDCTL_USER/PASSWORD` (apisix user); `init-etcd-auth.sh` clears them for its anonymous calls [16, 22]
- [x] Found while testing: piped `grep -q` under `pipefail` (SC2337) could make checks fail spuriously → here-strings in both init scripts

## 6. Custom plugins
- [x] Pick unique unused priorities: `async-http-logger` 416, `sync-http-logger` 417, `sync-redis-logger` 404 [11]
- [x] `async-http-logger`: correct latency in ms (sum of all upstream attempts, so `"a, b"` retries work — APISIX's own `latency_details_in_ms` breaks on them); `start_time` now in ms like http-logger [8]
- [x] `async-http-logger`: request body captured in the access phase (memory or nginx temp file, truncated to `max_req_body_bytes`) — not `core.request.get_body`, which rejects instead of truncating and calls `read_body()` (not allowed in the log phase); `request.size` → `var.request_length` [9]
- [x] `async-http-logger`: `redact_headers` option (default `authorization`, `proxy-authorization`, `apikey`, `x-api-key`, `cookie`, `set-cookie`) [10]
- [x] `sync-http-logger`: `max_inflight` backpressure + throttled warn; localize `tonumber` [12, 13]
- [x] `sync-redis-logger`: `max_inflight` backpressure; pool key includes user + `md5(password)` + ssl; `server_name` for TLS; localize globals [12, 13]
- [x] Tested against a live stack: redaction, 40 KB spooled body truncated, retries, Redis cap + per-db pools, fast sink 10/10, `max_inflight: 1` burst drops with throttled warnings and counters recover

## 7. Seed scripts (minimal, only what hardening breaks)
- [x] `seed/apisix-setup*.sh`, `seed/https_service_register.sh`: source `.env`, use `$APISIX_ADMIN_KEY` instead of the hard-coded key (also in a commented example). Tested: all three run cleanly against the new key [26]
- [x] `seed/consul-seed.sh`: source `.env`, send `X-Consul-Token: $CONSUL_REGISTRAR_TOKEN` on every call (curl wrapper, header via fd so the token stays off argv) [25]
- [x] `seed/consul-seed.sh`: `-fail-with-body` → `--fail-with-body` (curl rejected the single-dash form, so the registrations never ran) [25]
- [x] `service-registrar` policy: `node_prefix ""` read → **write**, needed for `/v1/catalog/register` of external nodes (remote hosts without an agent). Decided with user; trade-off: registrar can edit any node's catalog entry [25]
- [x] `/v1/agent/reload` in consul-seed.sh stays and gets 403 (needs management token) — accepted

## 8. Bootstrap & docs
- [x] `scripts/up.sh`: `.env` (generate if missing, reject placeholders) → `scp-net` → Consul + ACL init → etcd + auth init → APISIX. Auth is set up *before* APISIX starts, so no restart is needed. Idempotent; `CONSUL_PROJECT` / `APISIX_PROJECT` for throwaway runs [24]
- [x] `up.sh` handles password rotation: syncs etcd passwords before etcd is recreated, and restarts an `unhealthy` etcd so `--wait` doesn't give up (found while testing: changing `ETCD_APISIX_PASSWORD` left etcd unhealthy)
- [x] README: prerequisites, `.env` setup, `scripts/up.sh`, ports table, how to register local vs remote services (reachability for Consul health checks, `scp-net`, registrar token, **register IP addresses — APISIX does not resolve hostnames from discovery**), secret rotation, logs/health, custom plugin options, limitations. README examples tested end to end (catalog registration → route → 200; deregistration → 503 within ~1 s) [24, 25]

## 9. Verification (see PLANS.md → Verification)
- [x] Old `../api-gateway` stack and its volumes removed (`down -v` observed at 2026-12-06 20:26, done outside this session; `scp-net` network created during task 2)
- [x] `docker compose config` on both files; Lua syntax check on plugins
- [x] All containers healthy; no `failed to load plugin` in logs
- [x] Control API `/v1/schema` lists the 3 custom plugins
- [x] Admin API: old default key → 401, `.env` key → 200
- [x] etcd without creds → auth error; APISIX still works
- [x] Consul without token → denied; `seed/consul-seed.sh` with registrar token → services registered; route with `discovery_type: consul` proxies correctly
- [x] `seed/*.sh` run cleanly against the new admin key
- [x] Logger checks: latency fields, redaction, large body, Redis `LRANGE`, backpressure drops under load
- [x] Effective `nginx.conf` contains the moved settings

Verified 2026-12-06 on the real `consul` / `apisix` projects (started with `scripts/up.sh`), 52 checks, all passing. Test routes, Consul registration and helper containers (`verify-*`) removed afterwards; the stack was left running with the seed data (routes `authnz-service-route`, `geolocation-service-route` (forward-auth variant), `jsonplaceholder-service-route`; Consul services `geolocation-service`, `user-service`).

## 10. Service access security (PLANS.md section G)
- [x] `docker-compose-auth.yaml` (project `auth`): Keycloak (pinned, `start` + dev-file volume, `KC_HOSTNAME` = `KEYCLOAK_PUBLIC_URL`, backchannel dynamic, `127.0.0.1:8180`, health on 9000) and `authnz-service` (built from `./authnz-service`, no published port); log rotation on both [28]
- [x] `authnz-service/`: Node 24 + `jose`; `/auth/validate` (Bearer JWT via Keycloak JWKS, else `X-API-Key` hashed against `clients.json`; policy from `policies.json` on `X-Original-Path`; 401 / 403 / 200 + `X-User-Id`, `X-User-Roles`, `X-Auth-Method`), `/health`; `node:test` tests; Dockerfile (non-root) [29]
- [x] `scripts/init-keycloak.sh`: realm `scp` + role `mock-service:read`, clients `scp-gateway` (audience) and `scp-demo-client` (client_credentials, secret from `.env`, audience mapper, role); verify `aud` / `iss` / role of a test token [30]
- [x] `apisix_custom_plugins/auth-guard.lua` (unique priority, schema `auth_plugins` + public label) and add it to `plugins:` in `apisix.config.yaml` [31]
- [x] `scripts/init-apisix-security.sh`: global rule `default-deny`, plugin_configs `auth-oidc` and `auth-forward` (`X-Original-Path: $uri`, upstream/client headers, fail closed) [32]
- [x] `seed/apisix-seed.sh`: `mock-service-route` → `auth-oidc`; new `mock-service-fa-route` → `auth-forward` [33]
- [x] `.env.example` new keys; `up.sh`: generate new secrets, append missing keys to an existing `.env`, auth stack + init steps in order, `AUTH_PROJECT`, print Keycloak URL [34]
- [x] README "Securing services" (incl. the effect on existing `seed/apisix-setup*.sh` routes and swapping in the user's authnz-service via `FORWARD_AUTH_URI`), CLAUDE.md notes [35, 36]
- [x] Verification (PLANS.md → Verification for section G): guard 403 / public 200 / 404; OIDC 401 ×3 + 200; forward-auth 401 / 401 / 200 (key) / 200 (JWT) / 403 (no role) / header spoofing / `..` path / fail closed; `up.sh` idempotent
- [x] Found while testing: re-running `up.sh` invalidated APISIX's etcd token (`init-etcd-auth.sh` wrote passwords/permissions every run) and APISIX kept serving stale config → script writes only when needed and reports changes; `up.sh` restarts APISIX after a change [37]
- [x] Found while testing: Keycloak warns that "full scope allowed" is deprecated → `scp-demo-client` has `fullScopeAllowed: false` and an explicit role scope for `mock-service:read` [30]
- [x] Found while testing: `mocking` (access phase, priority 10900) answers before forward-auth runs → documented, verification uses a real upstream [38]

Verified 2026-12-06 on the real stack (additive, nothing deleted): `.env` gained the 5 new keys (mode 600 kept); Keycloak 26.8.2 runs in `start` mode with dev-file; `init-keycloak.sh` and `init-apisix-security.sh` pass and are idempotent (`up.sh` re-run: `etcd auth changed: no`, no `invalid auth token` afterwards); `/v1/schema` lists `auth-guard`; authnz-service tests 17/17 on Node 24 and 26. Gateway checks, all passing: guard (no auth 403, `auth: public` 200, auth plugin disabled via `_meta` 403, unknown path 404); `auth-oidc` (no token 401, garbage 401, master-realm token 401, demo token 200); `auth-forward` (no credentials 401 + `WWW-Authenticate`, wrong key 401, demo key 200, demo token 200, token without role 403, bad bearer + valid key 401, other auth-forward route without policy 403, `..` and `%2e%2e` traversal into it 403, spoofed `X-User-Id`/`X-User-Roles`/`X-Auth-Method` replaced before the upstream, authnz-service stopped 403 then 200 when back). Temporary routes, the echo container and the Keycloak test client were removed afterwards.
