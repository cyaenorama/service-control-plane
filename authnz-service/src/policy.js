// Per-path authorization policies (policies.json).
//
// A policy is { prefix, methods?, roles_any }. It applies to a request when the
// path equals the prefix or continues it at a segment boundary ("/a" covers
// "/a" and "/a/b", not "/ab"), and, if `methods` is set, the method is listed.
// The most specific (longest) matching prefix wins. No match means deny.

const ROLE_RE = /^[A-Za-z0-9._:\/-]+$/;
const METHOD_RE = /^[A-Z]+$/;

export function loadPolicies(list) {
  if (!Array.isArray(list)) throw new Error("policies: expected an array");
  return list.map((p, i) => {
    const where = `policies[${i}]`;
    if (typeof p?.prefix !== "string" || !p.prefix.startsWith("/")) {
      throw new Error(`${where}.prefix: must be a string starting with "/"`);
    }
    if (p.prefix.length > 1 && p.prefix.endsWith("/")) {
      throw new Error(`${where}.prefix: must not end with "/"`);
    }
    if (normalizePath(p.prefix) === null) {
      throw new Error(`${where}.prefix: must not contain "." or ".." segments or "//"`);
    }
    if (!Array.isArray(p.roles_any) || p.roles_any.length === 0 ||
        !p.roles_any.every((r) => typeof r === "string" && ROLE_RE.test(r))) {
      throw new Error(`${where}.roles_any: must be a non-empty array of role names`);
    }
    let methods = null;
    if (p.methods !== undefined) {
      if (!Array.isArray(p.methods) || p.methods.length === 0 ||
          !p.methods.every((m) => typeof m === "string" && METHOD_RE.test(m))) {
        throw new Error(`${where}.methods: must be a non-empty array of upper-case methods`);
      }
      methods = new Set(p.methods);
    }
    return { prefix: p.prefix, methods, roles_any: [...p.roles_any] };
  });
}

// The gateway sends the normalized request path ($uri). Anything that still
// looks un-normalized is refused rather than guessed at.
export function normalizePath(path) {
  if (typeof path !== "string" || !path.startsWith("/") || path.includes("\0")) return null;
  if (path.includes("//")) return null;
  const segments = path.split("/");
  if (segments.some((s) => s === "." || s === "..")) return null;
  return path;
}

function covers(prefix, path) {
  return prefix === "/" || path === prefix || path.startsWith(prefix + "/");
}

export function findPolicy(policies, method, path) {
  let best = null;
  for (const p of policies) {
    if (!covers(p.prefix, path)) continue;
    if (p.methods && !p.methods.has(method)) continue;
    if (!best || p.prefix.length > best.prefix.length) best = p;
  }
  return best;
}

export function hasAnyRole(policy, roles) {
  return policy.roles_any.some((r) => roles.includes(r));
}

export function isValidRole(role) {
  return typeof role === "string" && ROLE_RE.test(role);
}
