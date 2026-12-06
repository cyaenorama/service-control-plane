// forward-auth service for APISIX.
//
//   GET /auth/validate  decide on one gateway request (see README.md)
//   GET /health         liveness
//
// The gateway (forward-auth plugin) sends the client's Authorization and
// X-API-Key headers, plus X-Forwarded-Method and X-Original-Path (normalized
// $uri). A 2xx answer lets the request through and its X-User-* headers go to
// the upstream; any other status is returned to the client as is.

import http from "node:http";
import { pathToFileURL } from "node:url";
import { loadConfig } from "./config.js";
import { TokenError, buildKeyIndex, createJwtVerifier, lookupApiKey, remoteJwks } from "./credentials.js";
import { findPolicy, hasAnyRole, loadPolicies, normalizePath } from "./policy.js";

const BEARER_RE = /^Bearer[ \t]+([A-Za-z0-9._~+\/-]+=*)[ \t]*$/i;

function log(level, msg, fields = {}) {
  process.stdout.write(JSON.stringify({ ts: new Date().toISOString(), level, msg, ...fields }) + "\n");
}

function send(res, status, body, headers = {}) {
  const payload = body === undefined ? "" : JSON.stringify(body);
  res.writeHead(status, {
    ...headers,
    "Content-Type": "application/json",
    "Content-Length": Buffer.byteLength(payload),
    "Cache-Control": "no-store",
  });
  res.end(payload);
}

// Builds the request handler. `verifyJwt` is null when JWT support is off.
export function createHandler({ keyIndex, policies, verifyJwt }) {
  async function authenticate(req) {
    const authz = req.headers.authorization;
    if (authz && /^bearer\b/i.test(authz)) {
      const m = BEARER_RE.exec(authz);
      if (!m) return { error: 401, reason: "malformed_bearer", invalidToken: true };
      if (!verifyJwt) return { error: 401, reason: "bearer_not_accepted", invalidToken: true };
      try {
        const id = await verifyJwt(m[1]);
        return { method: "jwt", ...id };
      } catch (err) {
        if (err instanceof TokenError) return { error: 401, reason: err.code, invalidToken: true };
        log("error", "jwks_unavailable", { error: err.code ?? err.message });
        return { error: 503, reason: "jwks_unavailable" };
      }
    }
    const key = req.headers["x-api-key"];
    if (typeof key === "string" && key.length > 0) {
      const client = lookupApiKey(keyIndex, key);
      if (!client) return { error: 401, reason: "unknown_api_key" };
      return { method: "api-key", userId: client.id, clientId: client.id, roles: client.roles };
    }
    return { error: 401, reason: "no_credentials" };
  }

  async function validate(req, res) {
    const httpMethod = String(req.headers["x-forwarded-method"] ?? "").toUpperCase();
    const path = normalizePath(req.headers["x-original-path"]);
    const ctx = { http_method: httpMethod, path: req.headers["x-original-path"] };
    if (!/^[A-Z]+$/.test(httpMethod) || path === null) {
      log("warn", "decision", { ...ctx, status: 400, reason: "missing_or_bad_forward_headers" });
      return send(res, 400, { message: "bad request" });
    }

    const who = await authenticate(req);
    if (who.error) {
      log("info", "decision", { ...ctx, status: who.error, reason: who.reason });
      if (who.error === 503) return send(res, 503, { message: "authentication temporarily unavailable" });
      const challenge = who.invalidToken ? 'Bearer realm="scp", error="invalid_token"' : 'Bearer realm="scp"';
      return send(res, 401, { message: "unauthorized" }, { "WWW-Authenticate": challenge });
    }

    const subject = { auth_method: who.method, user_id: who.userId, client_id: who.clientId };
    const policy = findPolicy(policies, httpMethod, path);
    if (!policy) {
      log("info", "decision", { ...ctx, ...subject, status: 403, reason: "no_policy" });
      return send(res, 403, { message: "forbidden" });
    }
    if (!hasAnyRole(policy, who.roles)) {
      log("info", "decision", { ...ctx, ...subject, status: 403, reason: "missing_role", policy: policy.prefix });
      return send(res, 403, { message: "forbidden" });
    }

    log("info", "decision", { ...ctx, ...subject, status: 200, policy: policy.prefix });
    const headers = {
      "X-User-Id": who.userId,
      "X-User-Roles": who.roles.join(","),
      "X-Auth-Method": who.method,
    };
    if (who.clientId) headers["X-Client-Id"] = who.clientId;
    return send(res, 200, undefined, headers);
  }

  return async (req, res) => {
    const { pathname } = new URL(req.url ?? "/", "http://localhost");
    try {
      if (req.method === "GET" && pathname === "/health") return send(res, 200, { status: "ok" });
      if (req.method === "GET" && pathname === "/auth/validate") return await validate(req, res);
      return send(res, 404, { message: "not found" });
    } catch (err) {
      log("error", "unhandled", { error: err.message });
      if (!res.headersSent) send(res, 500, { message: "internal error" });
    }
  };
}

export function start(env = process.env) {
  const cfg = loadConfig(env);
  const { index: keyIndex, warnings } = buildKeyIndex(cfg.clients, env);
  for (const w of warnings) log("warn", "clients", { detail: w });
  const policies = loadPolicies(cfg.policies);
  const verifyJwt = cfg.jwt
    ? createJwtVerifier({ jwks: remoteJwks(cfg.jwt.jwksUrl), issuer: cfg.jwt.issuer, audience: cfg.jwt.audience })
    : null;

  const server = http.createServer(createHandler({ keyIndex, policies, verifyJwt }));
  // Longer than APISIX's forward-auth keepalive (60 s), so the gateway never
  // reuses a connection this side has just closed.
  server.keepAliveTimeout = 65_000;
  server.headersTimeout = 66_000;
  server.requestTimeout = 10_000;

  server.listen(cfg.port, () => {
    log("info", "listening", {
      port: cfg.port,
      api_key_clients: keyIndex.size,
      policies: policies.length,
      jwt: cfg.jwt ? { issuer: cfg.jwt.issuer, audience: cfg.jwt.audience } : false,
    });
  });
  for (const sig of ["SIGTERM", "SIGINT"]) {
    process.on(sig, () => server.close(() => process.exit(0)));
  }
  return server;
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  try {
    start();
  } catch (err) {
    log("error", "startup_failed", { error: err.message });
    process.exit(1);
  }
}
