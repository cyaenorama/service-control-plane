import assert from "node:assert/strict";
import { test } from "node:test";
import { SignJWT, createLocalJWKSet, exportJWK, generateKeyPair } from "jose";
import { TokenError, buildKeyIndex, createJwtVerifier, lookupApiKey, sha256hex } from "../src/credentials.js";

test("API keys: key_env is hashed, key_sha256 is used as is", () => {
  const { index, warnings } = buildKeyIndex(
    [
      { id: "a", key_env: "KEY_A", roles: ["r1"] },
      { id: "b", key_sha256: sha256hex("key-b"), roles: [] },
      { id: "c", key_env: "UNSET", roles: [] },
    ],
    { KEY_A: "key-a" },
  );
  assert.deepEqual(lookupApiKey(index, "key-a"), { id: "a", roles: ["r1"] });
  assert.equal(lookupApiKey(index, "key-b").id, "b");
  assert.equal(lookupApiKey(index, "nope"), null);
  assert.equal(lookupApiKey(index, ""), null);
  assert.equal(warnings.length, 1);
});

test("API keys: invalid client files are rejected", () => {
  assert.throws(() => buildKeyIndex([{ id: "a", roles: [] }], {}));
  assert.throws(() => buildKeyIndex([{ id: "a", key_sha256: "ABC", roles: [] }], {}));
  assert.throws(() => buildKeyIndex([{ id: "a", key_env: "K", key_sha256: sha256hex("x"), roles: [] }], { K: "x" }));
  assert.throws(() => buildKeyIndex([{ id: "a", key_env: "K", roles: [] }, { id: "a", key_env: "L", roles: [] }], { K: "x", L: "y" }));
  assert.throws(() => buildKeyIndex([{ id: "a", key_env: "K", roles: [] }, { id: "b", key_env: "L", roles: [] }], { K: "x", L: "x" }));
});

const ISS = "http://localhost:8180/realms/scp";
const AUD = "scp-gateway";
const { publicKey, privateKey } = await generateKeyPair("RS256");
const jwk = { ...(await exportJWK(publicKey)), kid: "k1", alg: "RS256", use: "sig" };
const verify = createJwtVerifier({ jwks: createLocalJWKSet({ keys: [jwk] }), issuer: ISS, audience: AUD });

function token(claims = {}, { iss = ISS, aud = AUD, exp = "5m", key = privateKey } = {}) {
  return new SignJWT({ typ: "Bearer", azp: "demo", realm_access: { roles: ["mock-service:read", "bad role"] }, ...claims })
    .setProtectedHeader({ alg: "RS256", kid: "k1" })
    .setSubject("1b2c3d4e-0000-4000-8000-000000000001")
    .setIssuer(iss)
    .setAudience(aud)
    .setIssuedAt()
    .setExpirationTime(exp)
    .sign(key);
}

test("JWT: a valid access token gives subject, client and valid roles", async () => {
  const id = await verify(await token());
  assert.deepEqual(id, { userId: "1b2c3d4e-0000-4000-8000-000000000001", clientId: "demo", roles: ["mock-service:read"] });
});

test("JWT: wrong issuer, audience, expiry, signature, typ are TokenErrors", async () => {
  const other = (await generateKeyPair("RS256")).privateKey;
  const cases = {
    issuer: await token({}, { iss: "http://evil/realms/scp" }),
    audience: await token({}, { aud: "account" }),
    expired: await token({}, { exp: Math.floor(Date.now() / 1000) - 60 }),
    signature: await token({}, { key: other }),
    idToken: await token({ typ: "ID" }),
    garbage: "a.b.c",
  };
  for (const [name, t] of Object.entries(cases)) {
    await assert.rejects(verify(t), TokenError, name);
  }
});

test("JWT: HS256 tokens are refused", async () => {
  const hs = await new SignJWT({ typ: "Bearer" })
    .setProtectedHeader({ alg: "HS256", kid: "k1" })
    .setSubject("x").setIssuer(ISS).setAudience(AUD).setExpirationTime("5m")
    .sign(new TextEncoder().encode("0123456789abcdef0123456789abcdef"));
  await assert.rejects(verify(hs), TokenError);
});
