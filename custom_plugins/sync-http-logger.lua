local core = require("apisix.core")
local http = require("resty.http")

local ngx = ngx

local plugin_name = "sync-http-logger"

local schema = {
    type = "object",
    properties = {
        uri = core.schema.uri_def,
        auth_header = { type = "string" },
        timeout = { type = "integer", minimum = 1, default = 3 },
        ssl_verify = { type = "boolean", default = false },
    },
    encrypt_fields = { "auth_header" },
    required = { "uri" },
}

local _M = {
    version = 0.1,
    priority = 409,
    name = plugin_name,
    schema = schema,
}

function _M.check_schema(conf)
    core.utils.check_https({ "uri" }, conf, plugin_name)
    core.utils.check_tls_bool({ "ssl_verify" }, conf, plugin_name)
    return core.schema.check(schema, conf)
end

-- Runs in a timer: cosockets are not available in the log phase itself.
local function send(premature, conf, body)
    if premature then
        return
    end

    local headers = { ["Content-Type"] = "application/json" }
    if conf.auth_header and conf.auth_header ~= "" then
        headers["Authorization"] = conf.auth_header
    end

    local httpc = http.new()
    httpc:set_timeout(conf.timeout * 1000)

    local res, err = httpc:request_uri(conf.uri, {
        method = "POST",
        body = body,
        headers = headers,
        ssl_verify = conf.ssl_verify,
    })

    if not res then
        core.log.error(plugin_name, ": request to ", conf.uri, " failed: ", err)
        return
    end

    if res.status >= 300 then
        core.log.error(plugin_name, ": ", conf.uri, " returned status ", res.status)
    end
end

function _M.log(conf, ctx)
    local service_id = ctx.service_id
    if not service_id and ctx.matched_service then
        service_id = ctx.matched_service.id
    end

    local var = ctx.var

    local body, err = core.json.encode({
        upstream = var.upstream_addr or "unknown",
        client_ip = var.remote_addr or "unknown",
        service_id = service_id or "unknown",
        route_id = ctx.route_id or "unknown",
        request_uri = var.request_uri,
        request_method = var.request_method,
        response_status = tonumber(var.status) or 0,
    })
    if not body then
        core.log.error(plugin_name, ": failed to encode log entry: ", err)
        return
    end

    -- One request per log entry, fired right away: no batching, no retries.
    local ok, terr = ngx.timer.at(0, send, conf, body)
    if not ok then
        core.log.error(plugin_name, ": failed to create timer: ", terr)
    end
end

return _M
