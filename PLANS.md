# Plan: fix & harden the service-control-plane stack

## Context
The analysis found that the repo's APISIX stack would not load its custom plugins (stale mount path), APISIX and Consul cannot talk to each other, about half of `apisix.config.yaml` uses keys APISIX 3.21 silently ignores, the custom loggers have data bugs, and everything is exposed with default/no credentials. Decisions taken with the user: **shared network for APISIX↔Consul**, **full security hardening**, **wire in the etcd config file**, **sync loggers get fixes + backpressure**. `postman_collection/` is out of scope; `seed/` is touched only where hardening would break it (#25, #26).

## Current & future setup (user answers, 2026-12-06)
| Topic | Decision | Effect on this plan |
|---|---|---|
| `../api-gateway` stack | **Replaced, start fresh** — old etcd data can be discarded | Tear down old `apisix` project incl. volumes before first `up` (see Caveat) |
| Target environment | **Multi-node / HA later** | This round stays single-node Compose, but nothing may hard-code single-node assumptions (#27); HA itself is future work |
| Upstream services | **Mixed** — some remote hosts, some local containers | Consul must reach both for health checks; local services join `scp-net`; self-registering services need a Consul token (#25) |
| Route management | **Admin API scripts** (`seed/`, Postman) | Seed scripts must read the admin key / Consul token from `.env` (#26) |
| Log sink | **Undecided** | Keep all three custom loggers usable; no built-in logger swap |
| Auth model | **Undecided** → **explore openid-connect (Keycloak) and forward-auth side by side, decide later** (2026-12-06) | Keep `jwt-auth`, `key-auth`, `openid-connect`, `forward-auth` all enabled; every route reached through APISIX must have auth from now on (section G) |
| TLS on 9443 | **Not yet** | No cert work; 9443 stays published but unused |
| Monitoring | **Not now** | Keep Prometheus endpoint on `127.0.0.1:9091`; no monitoring stack |

## Issue list (what will be fixed)

### A. Broken / not working
1. **Plugin mount path** — [docker-compose-apisix.yaml:10](docker-compose-apisix.yaml#L10) mounts `./custom_plugins` (renamed) → change to `./apisix_custom_plugins`.
2. **APISIX ↔ Consul isolated** — separate networks; discovery commented out with hard-coded IP and wrong `8600` (DNS) server.
3. **etcd config file unused** — flags in compose; file has `localhost` URLs and removed options (`enable-v2`, v2 `proxy-*`, `discovery-*`).

### B. APISIX config keys that are silently ignored ([apisix_conf/apisix.config.yaml](apisix_conf/apisix.config.yaml))
4. Move to real locations: `logs.*` → `nginx_config.error_log_level` + `nginx_config.http.access_log / access_log_format` (+ `access_log_format_escape: json`); `upstream.keepalive_*` → `nginx_config.http.upstream.*`; `upstream.client_max_body_size` → `nginx_config.http.client_max_body_size`.
5. Delete fake keys: top-level `dns`, `cache`, `security`, `node_status`, `config_center`, `enable_heartbeat`, `enable_reuseport`, `upstream.*_timeout`; `apisix.enable_heartbeat`; `etcd.keepalive`; `role_control_plane` / `role_data_plane`. Keep Docker DNS (do **not** set `dns_resolver: 8.8.8.8`).
6. `plugin_attr.log-rotate` has no effect → ~~add `log-rotate` to `plugins`~~ **resolved differently**: the image's log files are symlinks to stdout/stderr, which log-rotate would break; Docker log rotation on the apisix service instead.
7. Remove no-op env vars `APISIX_ADMIN_API_VERSION`, `APISIX_LOG_LEVEL`; fix misplaced comment on `extra_lua_path`.

### C. Custom plugin bugs ([apisix_custom_plugins/](apisix_custom_plugins/))
8. `async-http-logger`: `var.apisix_latency` doesn't exist (always 0); `upstream_latency` in seconds and breaks on retries (`"0.01, 0.02"`). Re-implement the `latency_details_in_ms` logic from `apisix/utils/log-util.lua:160` (it is local, not exported): sum comma-separated upstream times ×1000, apisix = total − upstream, clamp ≥ 0.
9. `async-http-logger`: request body taken from `ctx.req_body` (never set) / `$request_body` (empty when spooled to file) → capture it in the access phase (memory or temp file, truncated) — `core.request.get_body` is unsuitable (rejects oversize bodies, calls `read_body()` which the log phase forbids); `request.size` → `var.request_length`.
10. `async-http-logger`: headers logged incl. credentials → new `redact_headers` schema option, default `authorization, proxy-authorization, apikey, cookie, set-cookie`, values replaced with `"[REDACTED]"` (case-insensitive).
11. Priority collisions: 410 (= http-logger), 409 ×2 (= splunk-hec-logging) → give each plugin a unique unused priority: async 416, sync-http 417, sync-redis 404 (verified unused).
12. `sync-http-logger` & `sync-redis-logger` backpressure: per-worker in-flight counter, new schema field `max_inflight` (default 256); over the limit → drop entry + throttled `core.log.warn` (once per N seconds); decrement inside the timer on every path (incl. `premature`, via `pcall`).
13. `sync-redis-logger`: pool key `host:port:db` ignores credentials → `host:port:db:user:ngx.md5(password):ssl`; pass `server_name = redis_host` when `redis_ssl`; localize `ipairs`/`tostring`/`tonumber` (and `tonumber` in sync-http-logger).

### D. Security hardening
14. **Secrets out of git**: add `.env.example` (committed) and `.env` (gitignored) with `APISIX_ADMIN_KEY`, `APISIX_VIEWER_KEY`, `ETCD_ROOT_PASSWORD`, `ETCD_APISIX_PASSWORD`, `CONSUL_MGMT_TOKEN`, `CONSUL_APISIX_TOKEN`. Config uses APISIX `${{VAR}}` substitution (verified supported in `cli/file.lua`); compose passes the vars via `environment:`.
15. **Admin API**: `allow_admin` → `127.0.0.0/8, 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16`; publish as `127.0.0.1:9180`.
16. **etcd auth**: APISIX `deployment.etcd.user/password` from env. New idempotent `scripts/init-etcd-auth.sh` running `docker compose exec etcd /usr/local/bin/etcdctl …` (image is distroless, no shell — etcdctl 3.7 confirmed present): create `root`, user+role `apisix` with readwrite on prefix `/apisix`, then `auth enable`; skip if `auth status` already enabled.
17. **Consul ACLs**: in HCL `acl { enabled = true, default_policy = "deny", enable_token_persistence = true }`; management token and a separate least-privilege agent token (`CONSUL_AGENT_TOKEN`, policy `consul-agent`) injected via `CONSUL_LOCAL_CONFIG` env (supported by the image entrypoint, confirmed). New `scripts/init-consul-acl.sh`: create policy `apisix-discovery` (`service_prefix "" read`, `node_prefix "" read`) and token with `-secret=$CONSUL_APISIX_TOKEN`; idempotent. APISIX `discovery.consul.token: ${{CONSUL_APISIX_TOKEN}}` (field confirmed in consul discovery schema).
18. **Ports**: drop etcd `2380`; bind `2379`, `9091` (prometheus), `9092` (control), `8500`, `8600/udp` to `127.0.0.1`. Keep `9080/9443` public (gateway traffic).

### E. Networking, wiring, housekeeping
19. Shared external network `scp-net` used by both compose files (single network per container → Consul's `bind_addr 0.0.0.0` stays valid). Enable `discovery.consul.servers: ["http://consul:8500"]`, sane timeouts, `keepalive: true`.
20. etcd: fix [etcd_conf/etcd.config.yaml](etcd_conf/etcd.config.yaml) for containers (`data-dir: /etcd-data`, `0.0.0.0` listen, `etcd` advertise/initial-cluster, `enable-pprof: false`, remove removed keys), mount read-only, command → `etcd --config-file=/etc/etcd/etcd.config.yaml`.
21. Consul: remove CLI flags duplicated in HCL (keep `agent -config-dir=/consul/config`).
22. Re-enable healthchecks (etcd: `etcdctl endpoint health`; apisix: control API `/v1/healthcheck` via curl; consul: `consul members`) and `depends_on: condition: service_healthy`.
23. `.gitignore`: drop unused `*-data`/`apisix-log` entries, add `.env`.
24. New `scripts/up.sh`: create `scp-net` if missing → `up -d` consul → init Consul ACL → `up -d` apisix stack → init etcd auth → restart apisix. Plus a short **README** (prereqs, `.env` setup, `scripts/up.sh`, ports table).

### F. Follow-ups from the setup answers
25. **Consul registration with ACLs on** (mixed upstreams): add a `service-registrar` policy (`service_prefix "" { policy = "write" }`, `node_prefix "" { policy = "write" }` — node write is needed for catalog registration of external nodes) and token `CONSUL_REGISTRAR_TOKEN` in `init-consul-acl.sh`; `seed/consul-seed.sh` sends `X-Consul-Token`. Document that services which self-register use this token, that they must register an **IP address** (APISIX rejects hostnames from discovery: "no host allowed"), and that Consul health checks run from the Consul container, so remote service addresses must be reachable from Docker (local containers must be on `scp-net` and register their container name/IP).
26. **Seed scripts follow the new admin key**: `seed/*.sh` source `.env` and use `$APISIX_ADMIN_KEY` instead of the hard-coded default key (minimal change, nothing else in `seed/` is touched).
27. **HA-ready, single-node today**: etcd ignores env vars/flags when started with `--config-file`, so the compose service picks its file via `ETCD_CONFIG_FILE` (one file per member later); Consul `bootstrap_expect` / `retry_join` come from env vars with single-node defaults; APISIX `deployment.etcd.host` stays a list. Out of scope for this round, recorded as future work: 3-node etcd with TLS, 3 Consul servers with gossip encryption + TLS, APISIX control-plane/data-plane split, opening the `127.0.0.1`-bound ports to the cluster network.

### G. Service access security (decided 2026-12-06)
Today every route on the gateway is open (e.g. `GET :9080/mock-service/health` works without credentials). Decision: **every service reached through APISIX requires authentication from now on**. Two methods are set up side by side on example routes so they can be compared; which one becomes the default is decided later:
- **openid-connect** against Keycloak, run in this repo;
- **forward-auth** against an auth service. The user's own authnz-service (`192.168.0.107:5001`) is not reachable right now, so this repo gets its own Node.js **`authnz-service/`** (API key *or* Keycloak JWT, plus a per-path policy). The user's service can be swapped in later by changing `FORWARD_AUTH_URI`.

Verified in the APISIX 3.21 image:
- `apisix/init.lua:1017-1104`: in the access phase the route is first merged with its plugin_config and service, then global-rule *rewrite* runs, then route *rewrite* (openid-connect, priority 2599), then global-rule *access*, then route *access* (forward-auth, priority 2002). `api_ctx.plugins` holds the merged route plugins (flat `plugin, conf` pairs); global rules use `api_ctx.global_plugins` and don't overwrite it.
- `openid-connect.lua:924-933`: with `bearer_only` + `use_jwks` it verifies JWTs locally and needs no client secret.
- `forward-auth.lua`: always sends `X-Forwarded-{Proto,Method,Host,Uri,For}`, where `X-Forwarded-Uri` is the **raw** `$request_uri`; `extra_headers` values may contain nginx variables; a status ≥ 300 from the auth service goes back to the client (with `client_headers`); on success `upstream_headers` are copied to the upstream and client-sent copies of them are cleared; an unreachable auth service gives `status_on_error` (403) unless `allow_degradation` (default false).

28. **Auth stack compose file**: new `docker-compose-auth.yaml` (project `auth`, on `scp-net`) with two services, json-file log rotation on both.
    - **keycloak**: `quay.io/keycloak/keycloak` pinned to the current release, `start` with `KC_DB=dev-file` on a volume (`start-dev` as fallback if `start` refuses dev-file; Postgres is future work), `KC_HTTP_ENABLED=true`, `KC_HEALTH_ENABLED=true`. `KC_HOSTNAME=${KEYCLOAK_PUBLIC_URL}` (default `http://localhost:8180`) is the issuer clients see; `KC_HOSTNAME_BACKCHANNEL_DYNAMIC=true` lets APISIX and authnz-service fetch discovery/JWKS from `http://keycloak:8080` while the issuer stays the public URL (verify at implementation). Bootstrap admin `admin` / `KEYCLOAK_ADMIN_PASSWORD`. Port `127.0.0.1:8180:8080`. Healthcheck on management port 9000 `/health/ready`.
    - **authnz-service**: `build: ./authnz-service`; no published port (reachable only on `scp-net` as `authnz-service:5001`); env `KEYCLOAK_ISSUER`, `KEYCLOAK_JWKS_URL` (internal URL), `JWT_AUDIENCE=scp-gateway`, `AUTHNZ_DEMO_API_KEY`; healthcheck `node -e` fetch of `/health`.
29. **`authnz-service/`** (Node 24 LTS, ESM, `node:http`, single dependency `jose`):
    - `GET /auth/validate` — **authentication**: a `Bearer` token is verified with `jose` (`createRemoteJWKSet` on the internal JWKS URL, cached; issuer = `KEYCLOAK_ISSUER`, audience `scp-gateway`; subject = `azp`/`sub`, roles = `realm_access.roles`); an invalid token → **401**, with no fallback to the API key. Otherwise `X-API-Key` → SHA-256 → lookup in a map built from `clients.json`. No credentials → **401** + `WWW-Authenticate: Bearer`.
    - **Authorization**: the path comes from **`X-Original-Path`** (set by the gateway to the normalized `$uri`), never from the raw `X-Forwarded-Uri` — otherwise a raw `/a/../b` would be authorized with route `a`'s policy while nginx routes it to `b`. A `policies.json` entry (`{prefix, methods?, roles_any}`) matches on a path-segment boundary; no matching policy or no required role → **403** (the policy file is default-deny too).
    - Success → **200** with `X-User-Id`, `X-User-Roles` (comma-separated), `X-Auth-Method` (`jwt` | `api-key`). `GET /health` → 200. JSON-line logs (decision, subject, method, path); keys and tokens are never logged.
    - `clients.json` (committed) holds `{id, key_sha256 | key_env, roles}`: `demo-client` uses `key_env: AUTHNZ_DEMO_API_KEY` (hashed at startup), role `mock-service:read`; other clients store only the hash. `policies.json`: `[{ "prefix": "/mock-service-fa", "roles_any": ["mock-service:read"] }]`.
    - Files: `package.json`, `package-lock.json`, `src/{server,credentials,policy,config}.js`, `test/*.test.js` (`node:test`: policy matching incl. `..` and boundary cases, API key lookup, JWT with a local key pair — good / wrong issuer / wrong audience / expired), `Dockerfile` (`node:24-alpine` pinned, `npm ci --omit=dev`, runs as `node`), `.dockerignore`, short README.
30. **`scripts/init-keycloak.sh`** (idempotent, same pattern as `init-consul-acl.sh`; curl to `127.0.0.1:8180`, secrets via stdin / `-H @<(printf …)`, never argv): wait for readiness → admin token (`admin-cli` password grant, body from stdin) → ensure realm `scp` with realm role `mock-service:read` → ensure client `scp-gateway` (the API audience, no flows enabled) → ensure client `scp-demo-client` (confidential, client_credentials, secret `KEYCLOAK_DEMO_CLIENT_SECRET` re-synced on rotation, audience mapper adding `scp-gateway`, service account has `mock-service:read`) → verify a client_credentials token: `aud` ∋ `scp-gateway`, `iss` = `KEYCLOAK_PUBLIC_URL/realms/scp`, role present.
31. **Default deny — `auth-guard` custom plugin** (`apisix_custom_plugins/auth-guard.lua`, unused priority ~2610, checked with grep), run as a global rule in the access phase: no matched route → do nothing (APISIX's 404 stands); otherwise scan `api_ctx.plugins` for a name in `auth_plugins` (default: openid-connect, forward-auth, key-auth, jwt-auth, basic-auth, hmac-auth, ldap-auth, multi-auth, authz-keycloak). Plugins disabled with `_meta.disable` are already filtered out, so they count as no auth; `script` routes have no plugin list and are denied. A route labelled `auth: public` (label key/value configurable in the schema) is allowed. Otherwise `403 {"message":"route has no authentication configured"}` + warn log with the route id. The guard only checks that auth is *configured*; the auth plugin itself does the rejecting (openid-connect already ran in rewrite, forward-auth runs right after). Add to `plugins:` in `apisix.config.yaml`.
32. **`scripts/init-apisix-security.sh`** (idempotent, PUT with fixed IDs, admin key from `.env`), run by `up.sh` once APISIX is healthy:
    - global rule `default-deny` = `{"auth-guard": {}}`
    - plugin_config `auth-oidc` = openid-connect: `discovery` `http://keycloak:8080/realms/scp/.well-known/openid-configuration`, `client_id` `scp-gateway`, `bearer_only`, `use_jwks`, `claim_validator.issuer.valid_issuers` = `[KEYCLOAK_PUBLIC_URL/realms/scp]`, `claim_validator.audience` = `{required: true, match_with_client_id: true}`
    - plugin_config `auth-forward` = forward-auth: `uri` = `FORWARD_AUTH_URI` (default `http://authnz-service:5001/auth/validate`), `request_headers` `["Authorization","X-API-Key"]`, `extra_headers` `{"X-Original-Path": "$uri"}`, `upstream_headers` `["X-User-Id","X-User-Roles","X-Auth-Method"]`, `client_headers` `["WWW-Authenticate"]`, `timeout` 3000, `allow_degradation: false` (fail closed)
33. **Example routes** in `seed/apisix-seed.sh`: `mock-service-route` (`/mock-service/*`) gets `plugin_config_id: auth-oidc`; new `mock-service-fa-route` (`/mock-service-fa/*`, same Consul upstream) gets `plugin_config_id: auth-forward`. Both keep their own `proxy-rewrite`.
34. **Wiring**: `.env.example` gains `KEYCLOAK_ADMIN_PASSWORD`, `KEYCLOAK_DEMO_CLIENT_SECRET`, `AUTHNZ_DEMO_API_KEY` (secrets) and `KEYCLOAK_PUBLIC_URL`, `FORWARD_AUTH_URI` (settings). `up.sh` generates the new secrets and **appends keys from `.env.example` that are missing in an existing `.env`** (random values for secrets), so current `.env` files migrate; new order Consul → etcd → **auth stack (`up --build --wait`) + init-keycloak** → APISIX → **init-apisix-security**; `AUTH_PROJECT` for throwaway runs; prints the Keycloak URL.
35. **Existing seed routes**: `seed/apisix-setup*.sh` are not changed. The guard returns 403 on their routes without auth (`authnz-service-route`, `jsonplaceholder-service-route`); `geolocation-service-route` already has forward-auth inline and passes. Documented in the README with the fix: add a `plugin_config_id`, or the `auth: public` label for a route that is meant to be public.
36. **Docs**: README section "Securing services" (both methods; getting a token with curl client_credentials and calling a route; calling with an API key; adding a client with `printf %s "$KEY" | sha256sum` + restart; the public label; Keycloak URL/port; swapping `FORWARD_AUTH_URI` to the user's authnz-service later); CLAUDE.md notes (guard semantics, issuer vs backchannel URL, `X-Original-Path`, init order).
37. **Found while testing — etcd auth writes freeze a running APISIX**: `init-etcd-auth.sh` reset the apisix password and re-granted its permission on every run (twice per `up.sh`). Each write to etcd's auth store bumps the auth revision and invalidates all tokens; APISIX 3.21 then loops on `invalid auth token` in its config watch (≈200k log lines in minutes) and keeps serving stale config. Fix: the script only writes when something must change (password checked by logging in, permission checked with `role get`) and prints `etcd auth changed: yes|no`; `up.sh` restarts APISIX if it changed while APISIX was running.
38. **Found while testing — plugin order vs forward-auth**: an access-phase plugin with higher priority that answers on its own (e.g. `mocking`, 10900) responds before forward-auth (2002) runs. Documented in the README; openid-connect (rewrite phase) is not affected.

## Future work (decided "later", not in this round)
- HA topology (see #27), TLS termination on 9443, Prometheus/Grafana, choosing the log sink (may replace custom loggers with built-ins), choosing the auth model (then trim the `plugins` list).
- Service access, deferred from section G: **gateway-only backend access** (APISIX adds a secret header, backends reject requests without it, since backends like `192.168.0.106:3001` are reachable directly), **rate limiting** (`limit-count` / `limit-req` per consumer or IP), **CORS / IP allowlists** (`cors`, `ip-restriction` on selected routes).
- Keycloak: Postgres instead of dev-file, exposing token endpoints beyond localhost (needs TLS), user logins / roles / scopes per service.

## Files touched
`docker-compose-apisix.yaml`, `docker-compose-consul.yaml`, `apisix_conf/apisix.config.yaml`, `etcd_conf/etcd.config.yaml`, `consul_conf/consul.config.hcl`, the 3 `apisix_custom_plugins/*.lua`, `.gitignore`, `README.md`, `seed/*.sh` (admin key / Consul token only); new `.env.example`, `scripts/up.sh`, `scripts/init-etcd-auth.sh`, `scripts/init-consul-acl.sh`.

## Caveat
The currently running `apisix-apisix-1` / `apisix-etcd-1` belong to compose project `apisix` started from `../api-gateway/`. Decision: this repo **replaces** it and starts fresh, so before the first `up` run `docker compose -p apisix down -v` (removes those containers and the `apisix_etcd-data` / `apisix_apisix-data` volumes). Still confirm with the user right before running it, since it is destructive.

## Verification
1. `docker compose -f … config` for both files (syntax + env interpolation); `luac -p` / `docker exec … luajit -bl` on each plugin for syntax.
2. `scripts/up.sh` from clean; all containers `healthy`; `docker logs` APISIX shows no `failed to load plugin`.
3. `curl localhost:9092/v1/schema` lists the 3 custom plugins with new priorities; `curl localhost:9092/v1/plugins/reload` not needed.
4. Admin API: request with old default key → 401; with `.env` key → 200.
5. etcd: `etcdctl get /apisix --prefix` without creds → auth error; APISIX still reads/writes routes.
6. Consul: `curl localhost:8500/v1/catalog/services` without token → empty/403; register a test service (e.g. a `mailpit`/httpbin container on `scp-net`), create route with `discovery_type: consul` → `curl localhost:9080/...` proxies.
7. Loggers: point `async-http-logger` at a small echo sink (e.g. `nc`/httpbin container) → entry has non-zero `apisix_latency`, ms `upstream_latency`, redacted `authorization`, body for a >16 KB POST. `sync-redis-logger` against local `redis:8` → `LRANGE` shows entries. Backpressure: set `max_inflight: 1`, fire `ab -c 50` → warn log shows drops, no errors.
8. Confirm effective nginx config: `docker exec apisix grep -E "client_max_body_size|keepalive|log_format" /usr/local/apisix/conf/nginx.conf`.

### Verification for section G (on the real stack; additive, nothing deleted)
1. `docker compose … config` for all compose files; `luajit -bl` on `auth-guard.lua`; `node --test` for `authnz-service` inside the `node:24-alpine` image.
2. `./scripts/up.sh` on the running stack: `.env` gains the new keys, auth stack healthy, both init scripts pass, no `failed to load plugin`, `/v1/schema` lists `auth-guard`.
3. Guard: temporary route without auth → 403; same route with label `auth: public` → 200; unknown path → 404.
4. OIDC on `/mock-service/health`: no token → 401; garbage token → 401; master-realm `admin-cli` token (wrong issuer/audience) → 401; `scp-demo-client` client_credentials token → 200.
5. forward-auth on `/mock-service-fa/health`: no credentials → 401 + `WWW-Authenticate`; wrong API key → 401; demo API key → 200; Keycloak token → 200; token without the role → 403; a client-sent `X-User-Id` does not reach the upstream; `/mock-service-fa/../mock-service/health` gets no free pass; authnz-service stopped → fails closed.
6. Remove temporary routes; re-run `up.sh` to show it is idempotent.
