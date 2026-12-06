# Service Control Plane

An API gateway control plane that runs on Docker Compose:

- **Apache APISIX 3.21** is the gateway. Routes, upstreams and consumers are managed through its Admin API.
- **etcd 3.7** stores APISIX's configuration, with authentication on.
- **Consul 2.1** handles service discovery, with ACLs on. Upstreams can resolve their nodes from Consul.
- **Keycloak 26** is the identity provider, and **authnz-service** ([`authnz-service/`](authnz-service/), Node.js) is the forward-auth service. **Every route needs authentication** (see [Securing services](#securing-services)).
- **Custom APISIX plugins** are in [`apisix_custom_plugins/`](apisix_custom_plugins/): three loggers and `auth-guard` (default deny).

```
            clients
               │  :9080 / :9443
        ┌──────▼──────┐   config (user apisix)   ┌──────────┐
        │   APISIX    ├─────────────────────────►│   etcd   │
        └──┬───┬──────┘                          └──────────┘
           │   │ token check (JWKS) / forward-auth
           │   └──────────────►┌──────────┐  ┌────────────────┐
           │                   │ Keycloak │◄─┤ authnz-service │
           │                   └──────────┘  └────────────────┘
           │ discovery (read-only token)
        ┌──▼──────────┐   registration (registrar token)
        │   Consul    │◄──────────── services / seed scripts
        └─────────────┘
   all containers on the Docker network scp-net
```

## Prerequisites

- Docker with the Compose v2 plugin (`docker compose`)
- bash and openssl (used to generate `.env`)
- curl and jq (used by the seed scripts)

## Start

```bash
./scripts/up.sh
```

`up.sh` is safe to re-run. It:

1. creates `.env` with random secrets if it's missing, and adds any keys that are new in `.env.example` to an existing `.env`. It refuses to run if `.env` still has template values;
2. creates the shared network `scp-net`;
3. starts Consul and creates its ACL policies and tokens (`scripts/init-consul-acl.sh`);
4. starts etcd and turns on authentication (`scripts/init-etcd-auth.sh`);
5. builds and starts the auth stack (Keycloak and authnz-service), and sets up the Keycloak realm (`scripts/init-keycloak.sh`);
6. starts APISIX, which logs in to etcd as the `apisix` user from the start. Then it creates the default-deny global rule and the two auth plugin configs (`scripts/init-apisix-security.sh`).

If `init-etcd-auth.sh` had to change anything in etcd while APISIX was running, `up.sh` restarts APISIX. Any change to etcd's users, roles or passwords invalidates APISIX's etcd login, and APISIX 3.21 doesn't log in again by itself: it keeps serving stale config.

When it finishes, it prints the URLs. Then add the example routes and services:

```bash
./seed/apisix-setup.sh      # upstreams, services and routes through the Admin API
./seed/consul-seed.sh       # example service registrations in Consul
./seed/apisix-seed.sh       # routes to services discovered through Consul, with auth (run after consul-seed.sh)
```

### Stop

```bash
docker compose -f docker-compose-apisix.yaml down
docker compose -f docker-compose-auth.yaml down
docker compose -f docker-compose-consul.yaml down
```

Adding `-v` also **deletes the data volumes**: every route, consumer and etcd user, all Consul registrations and ACL tokens, and the Keycloak database. The next `up.sh` creates the users, tokens, realm and auth configs again, but routes and services have to be seeded again.

## Configuration and secrets

All secrets live in `.env`. It's gitignored, and [`.env.example`](.env.example) is the template. Docker Compose passes them to the containers, and APISIX reads them in [`apisix_conf/apisix.config.yaml`](apisix_conf/apisix.config.yaml) as `"${{NAME}}"`.

| Variable | Used for |
|---|---|
| `APISIX_ADMIN_KEY` | Admin API and dashboard, full access (header `X-API-KEY`); also used by `seed/*.sh` |
| `APISIX_VIEWER_KEY` | Admin API, read-only |
| `ETCD_ROOT_PASSWORD` | etcd superuser; only `init-etcd-auth.sh` uses it |
| `ETCD_APISIX_PASSWORD` | etcd user `apisix`, with read/write on `/apisix` only |
| `CONSUL_MGMT_TOKEN` | Consul management token: full access, the UI login, and `init-consul-acl.sh` |
| `CONSUL_AGENT_TOKEN` | the Consul server's own token |
| `CONSUL_APISIX_TOKEN` | APISIX discovery (reads services and nodes) |
| `CONSUL_REGISTRAR_TOKEN` | service registration (writes services and nodes); used by `seed/consul-seed.sh` |
| `KEYCLOAK_ADMIN_PASSWORD` | Keycloak admin user `admin` (console and `init-keycloak.sh`) |
| `KEYCLOAK_DEMO_CLIENT_SECRET` | secret of Keycloak client `scp-demo-client`, used to get tokens for the example routes |
| `AUTHNZ_DEMO_API_KEY` | API key of `demo-client` in authnz-service |
| `KEYCLOAK_PUBLIC_URL` | Keycloak URL as clients use it; it's the token issuer (default `http://localhost:8180`) |
| `FORWARD_AUTH_URI` | the auth service forward-auth calls (default `http://authnz-service:5001/auth/validate`) |
| `ETCD_CONFIG_FILE`, `CONSUL_NODE_NAME`, `CONSUL_BOOTSTRAP_EXPECT`, `CONSUL_RETRY_JOIN` | topology settings with single-node defaults |

**Changing secrets:**
- **`ETCD_APISIX_PASSWORD`:** edit `.env` and re-run `up.sh`. It updates the etcd password and recreates APISIX with the new value.
- **Consul tokens:** a changed value creates a *new* token, so delete the old one in the Consul UI.
- **`KEYCLOAK_DEMO_CLIENT_SECRET`, `AUTHNZ_DEMO_API_KEY`:** edit `.env` and re-run `up.sh`.
- **`KEYCLOAK_ADMIN_PASSWORD`:** change it in the Keycloak console first, then in `.env`. The value in `.env` is only used when Keycloak's database is created.
- **`ETCD_ROOT_PASSWORD`:** change it in etcd first (`etcdctl user passwd root`), then in `.env`.

Other files:
- [`etcd_conf/etcd.config.yaml`](etcd_conf/etcd.config.yaml) holds the complete etcd configuration. etcd ignores flags and environment variables when it starts from a config file.
- [`consul_conf/consul.config.hcl`](consul_conf/consul.config.hcl) holds the static Consul settings. Values that differ per node come from `.env`.

## Ports

| Port | Service | Bound to |
|---|---|---|
| 9080 / 9443 | APISIX gateway (HTTP / HTTPS) | all interfaces |
| 9180 | APISIX Admin API + dashboard (`/ui/`) | 127.0.0.1 |
| 9091 | Prometheus metrics (`/apisix/prometheus/metrics`) | 127.0.0.1 |
| 9092 | APISIX Control API (no auth) | 127.0.0.1 |
| 2379 | etcd client API (auth required) | 127.0.0.1 |
| 8500 | Consul HTTP API + UI (`/ui/`, token required) | 127.0.0.1 |
| 8180 | Keycloak (token endpoint, admin console `/admin/`) | 127.0.0.1 |
| 8600/udp | Consul DNS | 127.0.0.1 |

Inside `scp-net`, the containers reach each other by service name: `etcd:2379`, `consul:8500`, `keycloak:8080` and `authnz-service:5001`. authnz-service has no published port.

## Routing to services through Consul

### 1. Register the service in Consul

Every request needs the registrar token. **Register an IP address, not a hostname.** APISIX doesn't resolve hostnames it gets from discovery; it fails with "no host allowed", and the client gets a 502.

**A service in a container on this host:**
- Attach it to `scp-net`, and register the container's IP on that network:
  `docker inspect -f '{{(index .NetworkSettings.Networks "scp-net").IPAddress}}' <container>`
- Container IPs change when a container is recreated, so register again whenever that happens (or have the service register itself at startup).

**A service on another host without a Consul agent:** register it as an external node through the catalog, as `seed/consul-seed.sh` does:

```bash
set -a; . ./.env; set +a
curl --fail-with-body -X PUT http://127.0.0.1:8500/v1/catalog/register \
  -H @<(printf 'X-Consul-Token: %s\n' "$CONSUL_REGISTRAR_TOKEN") \
  -d '{"Node":"app-node-1","Address":"10.0.0.15",
       "Service":{"ID":"orders-1","Service":"orders","Address":"10.0.0.15","Port":8080}}'
```

**A service that registers itself** (with `/v1/agent/service/register` or a Consul client library) gets `CONSUL_REGISTRAR_TOKEN`. It sends it in the `X-Consul-Token` header, or in `CONSUL_HTTP_TOKEN` for the `consul` CLI.

Consul runs health checks (`"Check": {"HTTP": …}`) from inside the Consul container, so a checked address has to be reachable from there.

### 2. Point an upstream at it

```bash
set -a; . ./.env; set +a
curl -X PUT http://127.0.0.1:9180/apisix/admin/routes/orders \
  -H @<(printf 'X-API-KEY: %s\n' "$APISIX_ADMIN_KEY") \
  -d '{"uri":"/orders/*", "plugin_config_id":"auth-oidc",
       "upstream":{"type":"roundrobin","discovery_type":"consul","service_name":"orders"}}'
```

Without `plugin_config_id`, or another auth plugin, the route returns 403 (see the next section).

APISIX keeps a long-poll open to Consul, so new or removed instances take effect within seconds.

## Securing services

Every service behind the gateway needs authentication. The global rule `default-deny` runs the custom plugin `auth-guard`. It returns **403 `route has no authentication configured`** for any route that has no auth plugin, after merging the route's plugin config and service. An auth plugin that is disabled with `_meta.disable`, or limited with a `_meta.filter`, doesn't count. Paths that match no route still get 404.

A route picks one of two methods through `plugin_config_id`. Both are created by `scripts/init-apisix-security.sh`, and `seed/apisix-seed.sh` puts the same `mock-service` behind each:

| Plugin config | How it works | Example route |
|---|---|---|
| `auth-oidc` | `openid-connect`: APISIX verifies a Keycloak access token itself (signature via JWKS, issuer `KEYCLOAK_PUBLIC_URL/realms/scp`, audience `scp-gateway`). Any valid token passes, so there are no per-service rules yet. | `/mock-service/*` |
| `auth-forward` | `forward-auth`: APISIX asks [authnz-service](authnz-service/README.md) about each request. That service accepts a Keycloak token *or* an API key and checks per-path policies (`policies.json`). On success it adds `X-User-Id`, `X-User-Roles`, `X-Auth-Method` and `X-Client-Id` to the upstream request. | `/mock-service-fa/*` |

**Calling the example routes:**

```bash
set -a; . ./.env; set +a
# Keycloak token (client_credentials); clients must use KEYCLOAK_PUBLIC_URL, which is the issuer
TOKEN=$(printf %s "$KEYCLOAK_DEMO_CLIENT_SECRET" | curl -s http://localhost:8180/realms/scp/protocol/openid-connect/token \
  -d grant_type=client_credentials -d client_id=scp-demo-client --data-urlencode client_secret@- | jq -r .access_token)

curl -H "Authorization: Bearer $TOKEN" http://localhost:9080/mock-service/health      # auth-oidc
curl -H "Authorization: Bearer $TOKEN" http://localhost:9080/mock-service-fa/health   # auth-forward, token
curl -H "X-API-Key: $AUTHNZ_DEMO_API_KEY" http://localhost:9080/mock-service-fa/health  # auth-forward, API key
```

Without credentials, both routes return 401. On `auth-forward`, a valid caller without the policy's role gets 403. Tokens last 5 minutes.

**Adding a service:** register it in Consul, then create its route with `"plugin_config_id": "auth-oidc"` or `"auth-forward"`. For `auth-forward`, also add a policy for its path prefix to `authnz-service/policies.json`, give the role to the callers (Keycloak realm role or `clients.json`), and re-run `up.sh`.

**Public routes:** a route meant to be open, such as a health page, needs the label `"labels": {"auth": "public"}`.

**Using a different auth service:** set `FORWARD_AUTH_URI` in `.env`, for example to your own authnz-service, and re-run `up.sh`. The service gets `Authorization`, `X-API-Key`, `X-Original-Path` (the normalized path) and `X-Forwarded-Method`. A 2xx answer lets the request through. Any other status goes back to the client. If the service can't be reached, the client gets 403.

**Keycloak:** the admin console is at http://127.0.0.1:8180/admin/ (user `admin`, password `KEYCLOAK_ADMIN_PASSWORD`). `scripts/init-keycloak.sh` keeps the following in sync:
- realm `scp`;
- realm role `mock-service:read`;
- client `scp-gateway`, which is only the token audience;
- client `scp-demo-client`: client_credentials, an audience mapper for `scp-gateway`, and role `mock-service:read`.

For a new client, copy what the script does for `scp-demo-client`. Tokens need `aud` to include `scp-gateway`, or `auth-oidc` rejects them.

**Plugin order to keep in mind:** `forward-auth` runs in the access phase. A plugin on the same route that answers on its own in the access phase with a higher priority, such as `mocking`, does so *before* forward-auth runs, so the request bypasses forward-auth. `openid-connect` runs earlier, in the rewrite phase, so it isn't affected.

## Logs and health

```bash
docker compose -f docker-compose-apisix.yaml logs -f apisix   # JSON access log + error log
docker compose -f docker-compose-apisix.yaml ps               # health of APISIX and etcd
```

**APISIX logs:** both logs go to stdout and stderr, and Docker rotates them (json-file, 7 × 50 MB). Don't enable APISIX's `log-rotate` plugin: in this image the log files are symlinks to stdout and stderr, and the plugin would replace them with real files.

**Health checks:**
- **APISIX:** healthy once it has loaded its config from etcd and Consul discovery is ready. It's reported unhealthy while Consul is down. Once it's running, losing etcd doesn't change its status.
- **etcd:** checked with `etcdctl endpoint health`, logged in as the `apisix` user.
- **Consul:** healthy once it has an elected leader.
- **Keycloak:** `/health/ready` on its management port (9000, inside the container).
- **authnz-service:** `/health`. `docker compose -f docker-compose-auth.yaml logs -f authnz-service` shows one JSON line per decision.

## Custom plugins

The plugins live in [`apisix_custom_plugins/`](apisix_custom_plugins/), mounted at `/opt/apisix/plugins`. A plugin only loads if it's listed under `plugins:` in `apisix.config.yaml`. After changing one, run `docker compose -f docker-compose-apisix.yaml restart apisix`.

**`async-http-logger`** (priority 416) sends log entries in batches to an HTTP endpoint. It uses APISIX's batch processor, with `batch_max_size`, `inactive_timeout`, `max_retry_count` and so on.
- Request and response headers are logged by default. Credential headers are replaced with `[REDACTED]`; the option is `redact_headers`, and the default list is `authorization`, `proxy-authorization`, `apikey`, `x-api-key`, `cookie` and `set-cookie`.
- Request and response bodies are optional (`include_req_body`, `include_resp_body`), limited by `max_req_body_bytes` / `max_resp_body_bytes`.
- Latencies are in ms, and `start_time` is in epoch ms.

**`auth-guard`** (priority 2610) is the default-deny check described in [Securing services](#securing-services). It's used only in the global rule `default-deny`. Its options are `auth_plugins` (which plugins count as authentication), `public_label` (default `auth`=`public`), `status` and `message`.

**`sync-http-logger`** (priority 417) sends one HTTP POST per request.

**`sync-redis-logger`** (priority 404) appends one JSON entry per request to a Redis list (`key`; `max_entries` keeps only the newest N).

Both sync plugins send right after the response, without batching or retries. `max_inflight` (default 256 per nginx worker) caps how many sends can be pending at once; beyond it, entries are dropped and a warning is logged at most every 10 s.

Example:

```json
"plugins": {
  "async-http-logger": {
    "uri": "http://log-collector:8080/ingest",
    "batch_max_size": 100,
    "inactive_timeout": 5,
    "include_req_body": true,
    "max_req_body_bytes": 65536
  }
}
```

## Current limitations

- **Single node.** etcd and Consul each run one instance. The topology settings in `.env` and per-member etcd config files are the starting point for more nodes.
- **No TLS anywhere** (gateway 9443, etcd, Consul, Keycloak). That's why everything except the gateway ports is bound to 127.0.0.1. Keycloak is only reachable on localhost, so tokens can only be fetched from this host for now.
- **Keycloak uses its built-in file database** (`KC_DB=dev-file`) on a volume. That's fine for one node; use Postgres for anything more.
- **Deferred:** gateway-only backend access (backends can still be called directly), rate limiting, and CORS / IP allowlists.
- **Consul DNS (8600) returns nothing to anonymous queries.** Use the HTTP API with a token.
- **The Postman collections in [`postman_collection/`](postman_collection/) still contain APISIX's old default admin key.** Set their `api_key` variable to `APISIX_ADMIN_KEY`.
