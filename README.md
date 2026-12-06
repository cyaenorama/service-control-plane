# Service Control Plane

An API gateway control plane that runs on Docker Compose:

- **Apache APISIX 3.21** is the gateway. Routes, upstreams and consumers are managed through its Admin API.
- **etcd 3.7** stores APISIX's configuration, with authentication on.
- **Consul 2.1** handles service discovery, with ACLs on. Upstreams can resolve their nodes from Consul.
- **Three custom APISIX logger plugins** are in [`apisix_custom_plugins/`](apisix_custom_plugins/).

```
            clients
               │  :9080 / :9443
        ┌──────▼──────┐   config (user apisix)   ┌──────────┐
        │   APISIX    ├─────────────────────────►│   etcd   │
        └──────┬──────┘                          └──────────┘
               │ discovery (read-only token)
        ┌──────▼──────┐   registration (registrar token)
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

1. creates `.env` with random secrets if it's missing, and refuses to run if `.env` still has template values;
2. creates the shared network `scp-net`;
3. starts Consul and creates its ACL policies and tokens (`scripts/init-consul-acl.sh`);
4. starts etcd and turns on authentication (`scripts/init-etcd-auth.sh`);
5. starts APISIX, which logs in to etcd as the `apisix` user from the start.

When it finishes, it prints the URLs. Then add the example routes and services:

```bash
./seed/apisix-setup.sh      # upstreams, services and routes through the Admin API
./seed/consul-seed.sh       # example service registrations in Consul
./seed/apisix-seed.sh       # routes to services discovered through Consul (run after consul-seed.sh)
```

### Stop

```bash
docker compose -f docker-compose-apisix.yaml down
docker compose -f docker-compose-consul.yaml down
```

Adding `-v` also **deletes the data volumes**: every route, consumer and etcd user, plus all Consul registrations and ACL tokens. The next `up.sh` creates them again, but routes and services have to be seeded again.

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
| `ETCD_CONFIG_FILE`, `CONSUL_NODE_NAME`, `CONSUL_BOOTSTRAP_EXPECT`, `CONSUL_RETRY_JOIN` | topology settings with single-node defaults |

**Changing secrets:**
- **`ETCD_APISIX_PASSWORD`:** edit `.env` and re-run `up.sh`. It updates the etcd password and recreates APISIX with the new value.
- **Consul tokens:** a changed value creates a *new* token, so delete the old one in the Consul UI.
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
| 8600/udp | Consul DNS | 127.0.0.1 |

Inside `scp-net`, the containers reach each other by service name: `etcd:2379` and `consul:8500`.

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
  -d '{"uri":"/orders/*",
       "upstream":{"type":"roundrobin","discovery_type":"consul","service_name":"orders"}}'
```

APISIX keeps a long-poll open to Consul, so new or removed instances take effect within seconds.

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

## Custom plugins

The plugins live in [`apisix_custom_plugins/`](apisix_custom_plugins/), mounted at `/opt/apisix/plugins`. A plugin only loads if it's listed under `plugins:` in `apisix.config.yaml`. After changing one, run `docker compose -f docker-compose-apisix.yaml restart apisix`.

**`async-http-logger`** (priority 416) sends log entries in batches to an HTTP endpoint. It uses APISIX's batch processor, with `batch_max_size`, `inactive_timeout`, `max_retry_count` and so on.
- Request and response headers are logged by default. Credential headers are replaced with `[REDACTED]`; the option is `redact_headers`, and the default list is `authorization`, `proxy-authorization`, `apikey`, `x-api-key`, `cookie` and `set-cookie`.
- Request and response bodies are optional (`include_req_body`, `include_resp_body`), limited by `max_req_body_bytes` / `max_resp_body_bytes`.
- Latencies are in ms, and `start_time` is in epoch ms.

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
- **No TLS anywhere** (gateway 9443, etcd, Consul). That's why everything except the gateway ports is bound to 127.0.0.1.
- **Consul DNS (8600) returns nothing to anonymous queries.** Use the HTTP API with a token.
- **The Postman collections in [`postman_collection/`](postman_collection/) still contain APISIX's old default admin key.** Set their `api_key` variable to `APISIX_ADMIN_KEY`.
