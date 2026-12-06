// Authentication: API keys (clients.json) and Keycloak access tokens (JWT).

import { createHash } from "node:crypto";
import { createRemoteJWKSet, errors, jwtVerify } from "jose";
import { isValidRole } from "./policy.js";

const ID_RE = /^[A-Za-z0-9._:@-]+$/;
const SHA256_RE = /^[0-9a-f]{64}$/;
// Asymmetric algorithms only: the service never shares a secret with the IdP.
const JWT_ALGORITHMS = ["RS256", "RS384", "RS512", "PS256", "PS384", "PS512", "ES256", "ES384", "ES512", "EdDSA"];

export function sha256hex(value) {
  return createHash("sha256").update(value, "utf8").digest("hex");
}

// clients.json: [{ id, key_sha256 | key_env, roles }]. `key_env` names an
// environment variable holding the plain key (hashed here, never stored).
// Returns { index: Map<sha256, {id, roles}>, warnings: string[] }.
export function buildKeyIndex(clients, env = process.env) {
  if (!Array.isArray(clients)) throw new Error("clients: expected an array");
  const index = new Map();
  const ids = new Set();
  const warnings = [];
  clients.forEach((c, i) => {
    const where = `clients[${i}]`;
    if (typeof c?.id !== "string" || !ID_RE.test(c.id)) throw new Error(`${where}.id: invalid`);
    if (ids.has(c.id)) throw new Error(`${where}.id: duplicate "${c.id}"`);
    ids.add(c.id);
    if (!Array.isArray(c.roles) || !c.roles.every(isValidRole)) {
      throw new Error(`${where}.roles: must be an array of role names`);
    }
    if ((c.key_sha256 === undefined) === (c.key_env === undefined)) {
      throw new Error(`${where}: set exactly one of key_sha256 and key_env`);
    }
    let hash;
    if (c.key_sha256 !== undefined) {
      if (typeof c.key_sha256 !== "string" || !SHA256_RE.test(c.key_sha256)) {
        throw new Error(`${where}.key_sha256: must be 64 lower-case hex characters`);
      }
      hash = c.key_sha256;
    } else {
      const key = env[c.key_env];
      if (!key) {
        warnings.push(`${where} (${c.id}): ${c.key_env} is not set, client disabled`);
        return;
      }
      hash = sha256hex(key);
    }
    if (index.has(hash)) throw new Error(`${where}: same key as client "${index.get(hash).id}"`);
    index.set(hash, { id: c.id, roles: [...c.roles] });
  });
  return { index, warnings };
}

export function lookupApiKey(index, key) {
  if (typeof key !== "string" || key.length === 0) return null;
  return index.get(sha256hex(key)) ?? null;
}

export function remoteJwks(url) {
  return createRemoteJWKSet(new URL(url), {
    timeoutDuration: 3000,
    cooldownDuration: 30_000,
    cacheMaxAge: 10 * 60_000,
  });
}

// Returns async (token) => identity. Throws TokenError for a bad token, and
// passes other errors (IdP unreachable, broken JWKS) through.
export function createJwtVerifier({ jwks, issuer, audience }) {
  return async (token) => {
    let payload;
    try {
      ({ payload } = await jwtVerify(token, jwks, { issuer, audience, algorithms: JWT_ALGORITHMS }));
    } catch (err) {
      if (isTokenError(err)) throw new TokenError(err.code ?? "ERR_JWT_INVALID");
      throw err;
    }
    // Keycloak marks access tokens with typ "Bearer" (ID tokens: "ID").
    if (payload.typ !== undefined && payload.typ !== "Bearer") throw new TokenError("ERR_NOT_ACCESS_TOKEN");
    if (typeof payload.sub !== "string" || !ID_RE.test(payload.sub)) throw new TokenError("ERR_BAD_SUB");
    const roles = Array.isArray(payload.realm_access?.roles)
      ? payload.realm_access.roles.filter(isValidRole)
      : [];
    const clientId = typeof payload.azp === "string" && ID_RE.test(payload.azp) ? payload.azp : undefined;
    return { userId: payload.sub, clientId, roles };
  };
}

export class TokenError extends Error {
  constructor(code) {
    super(code);
    this.code = code;
  }
}

// Errors that mean "this token is not acceptable" (-> 401), as opposed to
// "the key set could not be fetched" (-> 503).
function isTokenError(err) {
  return err instanceof errors.JOSEError && !["ERR_JWKS_TIMEOUT", "ERR_JWKS_INVALID"].includes(err.code);
}
