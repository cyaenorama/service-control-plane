import assert from "node:assert/strict";
import http from "node:http";
import { after, before, test } from "node:test";
import { TokenError, buildKeyIndex } from "../src/credentials.js";
import { loadPolicies } from "../src/policy.js";
import { createHandler } from "../src/server.js";

let server;
let base;
let jwksDown = false;

before(async () => {
  const { index } = buildKeyIndex(
    [
      { id: "reader", key_env: "K1", roles: ["mock-service:read"] },
      { id: "nobody", key_env: "K2", roles: [] },
    ],
    { K1: "reader-key", K2: "nobody-key" },
  );
  const verifyJwt = async (t) => {
    if (jwksDown) throw new Error("fetch failed");
    if (t === "good") return { userId: "u1", clientId: "c1", roles: ["mock-service:read"] };
    if (t === "norole") return { userId: "u2", clientId: "c2", roles: [] };
    throw new TokenError("ERR_JWS_INVALID");
  };
  const policies = loadPolicies([{ prefix: "/mock-service-fa", roles_any: ["mock-service:read"] }]);
  server = http.createServer(createHandler({ keyIndex: index, policies, verifyJwt }));
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  base = `http://127.0.0.1:${server.address().port}`;
});
after(() => server.close());

function validate(headers, path = "/mock-service-fa/health") {
  return fetch(`${base}/auth/validate`, {
    headers: { "X-Forwarded-Method": "GET", ...(path === null ? {} : { "X-Original-Path": path }), ...headers },
  });
}

test("health", async () => {
  assert.equal((await fetch(`${base}/health`)).status, 200);
  assert.equal((await fetch(`${base}/nope`)).status, 404);
});

test("no credentials -> 401 with a Bearer challenge", async () => {
  const r = await validate({});
  assert.equal(r.status, 401);
  assert.match(r.headers.get("www-authenticate"), /^Bearer realm="scp"$/);
});

test("API key: unknown 401, no role 403, reader 200 with identity headers", async () => {
  assert.equal((await validate({ "X-API-Key": "wrong" })).status, 401);
  assert.equal((await validate({ "X-API-Key": "nobody-key" })).status, 403);
  const r = await validate({ "X-API-Key": "reader-key" });
  assert.equal(r.status, 200);
  assert.equal(r.headers.get("x-user-id"), "reader");
  assert.equal(r.headers.get("x-user-roles"), "mock-service:read");
  assert.equal(r.headers.get("x-auth-method"), "api-key");
});

test("JWT: good 200, no role 403, invalid 401 without falling back to the API key", async () => {
  const ok = await validate({ Authorization: "Bearer good" });
  assert.equal(ok.status, 200);
  assert.equal(ok.headers.get("x-auth-method"), "jwt");
  assert.equal(ok.headers.get("x-client-id"), "c1");
  assert.equal((await validate({ Authorization: "Bearer norole" })).status, 403);
  const bad = await validate({ Authorization: "Bearer bad", "X-API-Key": "reader-key" });
  assert.equal(bad.status, 401);
  assert.match(bad.headers.get("www-authenticate"), /invalid_token/);
  assert.equal((await validate({ Authorization: "Bearer" })).status, 401);
});

test("JWKS unreachable -> 503 (fail closed)", async () => {
  jwksDown = true;
  try {
    assert.equal((await validate({ Authorization: "Bearer good" })).status, 503);
  } finally {
    jwksDown = false;
  }
});

test("paths: no policy 403, un-normalized or missing 400", async () => {
  const key = { "X-API-Key": "reader-key" };
  assert.equal((await validate(key, "/mock-service/health")).status, 403);
  assert.equal((await validate(key, "/mock-service-fax")).status, 403);
  assert.equal((await validate(key, "/mock-service-fa/../mock-service")).status, 400);
  assert.equal((await validate(key, null)).status, 400);
});
