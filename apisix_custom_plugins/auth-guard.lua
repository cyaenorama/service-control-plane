--
-- auth-guard: default deny for routes without authentication.
--
-- Meant to run as a global rule (scripts/init-apisix-security.sh creates
-- global rule "default-deny" = {"auth-guard": {}}). In the access phase it
-- looks at the plugins of the matched route -- already merged with its
-- plugin_config and service -- and refuses the request with 403 unless one of
-- them is an auth plugin, or the route carries the public label.
--
-- It only checks that authentication is *configured*; the auth plugin itself
-- rejects bad credentials. That works because of the phase order in
-- apisix/init.lua: route rewrite (openid-connect, key-auth, jwt-auth, ...) runs
-- before global-rule access, and route access (forward-auth) right after it.
--
-- Counted as "no auth":
--   * auth plugins disabled with _meta.disable (APISIX drops them from the list)
--   * auth plugins with a _meta.filter (they may be skipped for some requests)
--   * routes using `script` (no plugin list)
-- Requests that match no route are left alone (APISIX answers 404).
--
local core = require("apisix.core")
local ipairs = ipairs
local type = type

local plugin_name = "auth-guard"

local default_auth_plugins = {
    "openid-connect", "forward-auth", "key-auth", "jwt-auth", "basic-auth",
    "hmac-auth", "ldap-auth", "multi-auth", "authz-keycloak",
}

local schema = {
    type = "object",
    properties = {
        auth_plugins = {
            type = "array",
            items = { type = "string", minLength = 1 },
            minItems = 1,
            uniqueItems = true,
            default = default_auth_plugins,
            description = "plugins that count as authentication",
        },
        public_label = {
            type = "object",
            properties = {
                key = { type = "string", minLength = 1, default = "auth" },
                value = { type = "string", minLength = 1, default = "public" },
            },
            default = { key = "auth", value = "public" },
            description = "routes with this label need no authentication",
        },
        status = { type = "integer", minimum = 400, maximum = 599, default = 403 },
        message = {
            type = "string",
            default = "route has no authentication configured",
        },
    },
}

local _M = {
    version = 0.1,
    priority = 2610,
    name = plugin_name,
    schema = schema,
}


function _M.check_schema(conf)
    return core.schema.check(schema, conf)
end


-- api_ctx.plugins is a flat list: plugin object, its conf, plugin object, ...
local function has_auth_plugin(conf, plugins)
    if type(plugins) ~= "table" then
        return false
    end
    for i = 1, #plugins, 2 do
        local name = plugins[i].name
        local plugin_conf = plugins[i + 1]
        local meta = type(plugin_conf) == "table" and plugin_conf._meta
        if not (meta and meta.filter) then
            for _, auth_name in ipairs(conf.auth_plugins) do
                if name == auth_name then
                    return true
                end
            end
        end
    end
    return false
end


function _M.access(conf, ctx)
    local route = ctx.matched_route
    if not route then
        return
    end

    local labels = route.value and route.value.labels
    if labels and labels[conf.public_label.key] == conf.public_label.value then
        return
    end

    if has_auth_plugin(conf, ctx.plugins) then
        return
    end

    core.log.warn("auth-guard: denied request to route ", ctx.route_id or "?",
                  " (", ctx.route_name or "", "): no authentication configured")
    return conf.status, { message = conf.message }
end


return _M
