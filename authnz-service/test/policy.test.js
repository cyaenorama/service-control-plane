import assert from "node:assert/strict";
import { test } from "node:test";
import { findPolicy, hasAnyRole, loadPolicies, normalizePath } from "../src/policy.js";

const policies = loadPolicies([
  { prefix: "/svc", roles_any: ["svc:read"] },
  { prefix: "/svc/admin", roles_any: ["svc:admin"] },
  { prefix: "/write", methods: ["POST"], roles_any: ["w"] },
]);

test("prefix matches on a segment boundary", () => {
  assert.equal(findPolicy(policies, "GET", "/svc").prefix, "/svc");
  assert.equal(findPolicy(policies, "GET", "/svc/x/y").prefix, "/svc");
  assert.equal(findPolicy(policies, "GET", "/svcx"), null);
  assert.equal(findPolicy(policies, "GET", "/other"), null);
});

test("longest prefix wins", () => {
  assert.equal(findPolicy(policies, "GET", "/svc/admin/users").prefix, "/svc/admin");
  assert.equal(findPolicy(policies, "GET", "/svc/administrator").prefix, "/svc");
});

test("methods restrict a policy", () => {
  assert.equal(findPolicy(policies, "POST", "/write/a").prefix, "/write");
  assert.equal(findPolicy(policies, "GET", "/write/a"), null);
});

test("roles_any", () => {
  const p = findPolicy(policies, "GET", "/svc");
  assert.equal(hasAnyRole(p, ["x", "svc:read"]), true);
  assert.equal(hasAnyRole(p, ["svc:admin"]), false);
  assert.equal(hasAnyRole(p, []), false);
});

test("un-normalized paths are refused", () => {
  for (const bad of [undefined, "", "svc", "/svc/../admin", "/svc/./x", "/..", "//svc", "/svc//x", "/a\0b"]) {
    assert.equal(normalizePath(bad), null, String(bad));
  }
  assert.equal(normalizePath("/svc/x"), "/svc/x");
  assert.equal(normalizePath("/svc/..x"), "/svc/..x");
});

test("invalid policy files are rejected", () => {
  assert.throws(() => loadPolicies({}));
  assert.throws(() => loadPolicies([{ prefix: "svc", roles_any: ["a"] }]));
  assert.throws(() => loadPolicies([{ prefix: "/svc/", roles_any: ["a"] }]));
  assert.throws(() => loadPolicies([{ prefix: "/svc/../x", roles_any: ["a"] }]));
  assert.throws(() => loadPolicies([{ prefix: "/svc", roles_any: [] }]));
  assert.throws(() => loadPolicies([{ prefix: "/svc", roles_any: ["a"], methods: ["get"] }]));
});
