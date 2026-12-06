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
| Auth model | **Undecided** | Keep `jwt-auth`, `key-auth`, `openid-connect`, `forward-auth` all enabled |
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

## Future work (decided "later", not in this round)
- HA topology (see #27), TLS termination on 9443, Prometheus/Grafana, choosing the log sink (may replace custom loggers with built-ins), choosing the auth model (then trim the `plugins` list).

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
