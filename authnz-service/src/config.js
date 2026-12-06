// Configuration from the environment and the two JSON files.

import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

const appDir = fileURLToPath(new URL("..", import.meta.url));

function readJson(path) {
  try {
    return JSON.parse(readFileSync(path, "utf8"));
  } catch (err) {
    throw new Error(`cannot read ${path}: ${err.message}`);
  }
}

export function loadConfig(env = process.env) {
  const port = Number(env.PORT ?? 5001);
  if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error("PORT: invalid");

  // JWT support is on when both are set: the issuer clients see, and where
  // this service fetches the signing keys from (may be an internal URL).
  const issuer = env.KEYCLOAK_ISSUER || undefined;
  const jwksUrl = env.KEYCLOAK_JWKS_URL || undefined;
  if (Boolean(issuer) !== Boolean(jwksUrl)) {
    throw new Error("KEYCLOAK_ISSUER and KEYCLOAK_JWKS_URL must be set together");
  }

  return {
    port,
    jwt: issuer ? { issuer, jwksUrl, audience: env.JWT_AUDIENCE || "scp-gateway" } : null,
    clients: readJson(env.CLIENTS_FILE || `${appDir}clients.json`),
    policies: readJson(env.POLICIES_FILE || `${appDir}policies.json`),
  };
}
