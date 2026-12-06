local core = require("apisix.core")
local http = require("resty.http")

local ngx      = ngx
local pcall    = pcall
local tonumber = tonumber

local plugin_name = "sync-http-logger"

-- How often (seconds) to report entries dropped by max_inflight.
local DROP_REPORT_INTERVAL = 10

local schema = {
    type = "object",
    properties = {
        uri = core.schema.uri_def,
        auth_header = { type = "string" },
        timeout = { type = "integer", minimum = 1, default = 3 },
        ssl_verify = { type = "boolean", default = false },
        -- Max log requests in flight per nginx worker (shared by all routes
        -- using this plugin). Beyond it entries are dropped, not queued.
        max_inflight = { type = "integer", minimum = 1, default = 256 },
    },
    encrypt_fields = { "auth_header" },
    required = { "uri" },
}

local _M = {
    version = 0.2,
    -- Unique among built-ins (409 is splunk-hec-logging).
    priority = 417,
    name = plugin_name,
    schema = schema,
}

function _M.check_schema(conf)
    core.utils.check_https({ "uri" }, conf, plugin_name)
    core.utils.check_tls_bool({ "ssl_verify" }, conf, plugin_name)
    return core.schema.check(schema, conf)
end

-- Per-worker backpressure state. "sync" = one request per log entry, sent
-- right away from a timer (no batching, no retries); without a cap a slow
-- endpoint would pile up timers and connections without limit.
local inflight = 0
local dropped = 0
local last_drop_report = 0

local function report_drop(max_inflight)
    dropped = dropped + 1
    local now = ngx.now()
    if now - last_drop_report >= DROP_REPORT_INTERVAL then
        core.log.warn(plugin_name, ": max_inflight (", max_inflight, ") reached, dropped ",
                      dropped, " log entries since last report")
        dropped = 0
        last_drop_report = now
    end
end

local function post(conf, body)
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

-- Runs in a timer: cosockets are not available in the log phase itself.
-- Always releases its in-flight slot, also on worker shutdown (premature)
-- and if post() throws.
local function send(premature, conf, body)
    if not premature then
        local ok, err = pcall(post, conf, body)
        if not ok then
            core.log.error(plugin_name, ": ", err)
        end
    end
    inflight = inflight - 1
end

function _M.log(conf, ctx)
    if inflight >= conf.max_inflight then
        report_drop(conf.max_inflight)
        return
    end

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

    inflight = inflight + 1
    local ok, terr = ngx.timer.at(0, send, conf, body)
    if not ok then
        inflight = inflight - 1
        core.log.error(plugin_name, ": failed to create timer: ", terr)
    end
end

return _M
