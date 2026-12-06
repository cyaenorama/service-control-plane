# authnz-service

A small forward-auth service for APISIX, written in Node.js 24 with one dependency ([`jose`](https://github.com/panva/jose)). APISIX's `forward-auth` plugin (plugin config `auth-forward`) calls it once per request, and its answer decides whether the request goes through.

It runs in `docker-compose-auth.yaml` on `scp-net` as `authnz-service:5001`. It has no published port, so only the gateway can reach it.

## `GET /auth/validate`

**Request headers**, as sent by APISIX:

| Header | Source |
|---|---|
| `Authorization` | client (`request_headers`) |
| `X-API-Key` | client (`request_headers`) |
| `X-Original-Path` | gateway: the normalized request path `$uri` (`extra_headers`) |
| `X-Forwarded-Method` | gateway (always sent) |

The policy is matched on `X-Original-Path`, never on the raw `X-Forwarded-Uri`. If it used the raw URI, a request for `/a/../b` would be checked against the policy for `/a` while nginx actually routes it to `/b`.

**Authentication:**
- **`Authorization: Bearer <token>`:** the token must be a Keycloak access token. Its signature is checked against the realm's JWKS (fetched from Keycloak inside `scp-net` and cached), and so are `iss` (`KEYCLOAK_ISSUER`), `aud` (contains `JWT_AUDIENCE`) and `exp`. Roles come from `realm_access.roles`. An invalid token is rejected; the service does **not** fall back to the API key.
- **Otherwise `X-API-Key`:** the key's SHA-256 is looked up in `clients.json`.
- **Neither header present:** 401.

**Authorization:** the policy in `policies.json` with the longest prefix that matches the path is used. A prefix matches at a path-segment boundary, so `/a` covers `/a` and `/a/b` but not `/ab`. The policy can also restrict methods. The caller needs at least one role from `roles_any`. If no policy matches, the request is denied.

**Responses:**

| Status | Meaning | Goes back to the client as |
|---|---|---|
| 200 | allowed. `X-User-Id`, `X-User-Roles` (comma-separated), `X-Auth-Method` (`jwt` or `api-key`) and `X-Client-Id` are copied to the upstream request; values the client sent for these headers are dropped | (the request is proxied) |
| 400 | `X-Original-Path` or `X-Forwarded-Method` is missing or not normalized | 400 |
| 401 | missing, unknown or invalid credentials (`WWW-Authenticate: Bearer realm="scp"`) | 401 |
| 403 | authenticated, but no policy matches or the caller lacks the role | 403 |
| 503 | the Keycloak JWKS can't be fetched | 503 |

If the service itself is down, APISIX answers 403 (`allow_degradation: false`).

`GET /health` returns 200. The service logs one JSON line per decision: status, reason, path, method, subject. Keys and tokens are never logged.

## Files

**`clients.json`** (API key clients; the file is baked into the image):

```json
[
  { "id": "demo-client", "key_env": "AUTHNZ_DEMO_API_KEY", "roles": ["mock-service:read"] },
  { "id": "billing-job", "key_sha256": "<64 hex chars>", "roles": ["billing:write"] }
]
```

Each client sets exactly one of `key_env` or `key_sha256`:
- **`key_env`** names an environment variable that holds the key. The variable is set in `docker-compose-auth.yaml` from `.env`. If it's empty, the client is disabled and a warning is logged.
- **`key_sha256`** is the hash of the key. The key itself is never stored. To add a client:

```bash
KEY=$(openssl rand -hex 24)                 # give this to the client
printf %s "$KEY" | sha256sum | cut -d' ' -f1  # put this in clients.json
```

**`policies.json`:**

```json
[
  { "prefix": "/mock-service-fa", "roles_any": ["mock-service:read"] },
  { "prefix": "/orders", "methods": ["POST", "PUT"], "roles_any": ["orders:write"] }
]
```

After changing either file, rebuild and restart the service with `./scripts/up.sh`, or `docker compose -f docker-compose-auth.yaml up -d --build authnz-service`. Keycloak roles are realm roles; `scripts/init-keycloak.sh` shows how to create one and assign it to a client.

## Environment

| Variable | Default | |
|---|---|---|
| `PORT` | `5001` | |
| `KEYCLOAK_ISSUER` | (none) | expected `iss`. Set both of these or neither; without them, Bearer tokens are rejected |
| `KEYCLOAK_JWKS_URL` | (none) | where the signing keys are fetched |
| `JWT_AUDIENCE` | `scp-gateway` | required `aud` |
| `CLIENTS_FILE`, `POLICIES_FILE` | `clients.json`, `policies.json` in the app directory | |

## Development

```bash
cd authnz-service
npm ci
npm test        # node:test: policy matching, API keys, JWT checks, HTTP handler
```

You can also run the tests without a local Node:

```bash
docker run --rm -v "$PWD":/app -w /app node:24.23.0-alpine sh -c 'npm ci && node --test'
```
