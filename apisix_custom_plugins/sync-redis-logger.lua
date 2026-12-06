local core        = require("apisix.core")
local redis       = require("resty.redis")

local ngx         = ngx
local type        = type
local ipairs      = ipairs
local pcall       = pcall
local tostring    = tostring
local tonumber    = tonumber

local plugin_name = "sync-redis-logger"

-- How often (seconds) to report entries dropped by max_inflight.
local DROP_REPORT_INTERVAL = 10

local schema = {
    type = "object",
    properties = {
        redis_host = { type = "string", minLength = 2 },
        redis_port = { type = "integer", minimum = 1, default = 6379 },
        redis_username = { type = "string", minLength = 1 },
        redis_password = { type = "string", minLength = 0 },
        redis_database = { type = "integer", minimum = 0, default = 0 },
        redis_timeout = { type = "integer", minimum = 1, default = 1000 }, -- ms
        redis_ssl = { type = "boolean", default = false },
        redis_ssl_verify = { type = "boolean", default = false },
        -- entries are RPUSHed onto this list as JSON strings
        key = { type = "string", minLength = 1, default = "__apisix:logger" },
        -- optional cap: keep only the newest N entries in the list
        max_entries = { type = "integer", minimum = 1 },
        -- Max Redis writes in flight per nginx worker (shared by all routes
        -- using this plugin). Beyond it entries are dropped, not queued.
        max_inflight = { type = "integer", minimum = 1, default = 256 },
    },
    encrypt_fields = { "redis_password" },
    required = { "redis_host" },
}

local _M = {
    version = 0.2,
    -- Unique among built-ins (409 is splunk-hec-logging).
    priority = 404,
    name = plugin_name,
    schema = schema,
}

function _M.check_schema(conf)
    return core.schema.check(schema, conf)
end

-- Per-worker backpressure state. "sync" = one Redis write per log entry, sent
-- right away from a timer (no batching, no retries); without a cap a slow
-- Redis would pile up timers and connections without limit.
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

-- Keepalive pool name. A pooled connection keeps its AUTH and SELECT, so the
-- pool must differ for every host/port/db/credentials/TLS combination; the
-- password is hashed to keep it out of the name.
local function pool_name(conf, db)
    return conf.redis_host .. ":" .. conf.redis_port .. ":" .. db
        .. ":" .. (conf.redis_username or "")
        .. ":" .. ngx.md5(conf.redis_password or "")
        .. ":" .. (conf.redis_ssl and "tls" or "plain")
end

local function push(conf, body)
    local red = redis:new()
    red:set_timeout(conf.redis_timeout)

    local db = conf.redis_database or 0
    local ok, err = red:connect(conf.redis_host, conf.redis_port, {
        ssl = conf.redis_ssl,
        ssl_verify = conf.redis_ssl_verify,
        -- SNI and certificate hostname check
        server_name = conf.redis_ssl and conf.redis_host or nil,
        pool = pool_name(conf, db),
    })
    if not ok then
        return nil, "connect failed: " .. (err or "unknown error")
    end

    -- AUTH/SELECT are only needed on a fresh (non-pooled) connection
    if red:get_reused_times() == 0 then
        if conf.redis_password and conf.redis_password ~= "" then
            local res, aerr
            if conf.redis_username then
                res, aerr = red:auth(conf.redis_username, conf.redis_password)
            else
                res, aerr = red:auth(conf.redis_password)
            end
            if not res then
                red:close()
                return nil, "auth failed: " .. (aerr or "unknown error")
            end
        end

        if db > 0 then
            local res, serr = red:select(db)
            if not res then
                red:close()
                return nil, "select db failed: " .. (serr or "unknown error")
            end
        end
    end

    red:init_pipeline()
    red:rpush(conf.key, body)
    if conf.max_entries then
        red:ltrim(conf.key, -conf.max_entries, -1)
    end

    local results, perr = red:commit_pipeline()
    if not results then
        red:close()
        return nil, "pipeline failed: " .. (perr or "unknown error")
    end

    for _, r in ipairs(results) do
        if type(r) == "table" and r[1] == false then
            red:close()
            return nil, "redis error: " .. tostring(r[2])
        end
    end

    red:set_keepalive(10000, 100)
    return true
end

-- Runs in a timer: cosockets are not available in the log phase itself.
-- Always releases its in-flight slot, also on worker shutdown (premature)
-- and if push() throws.
local function send(premature, conf, body)
    if not premature then
        local ok, res, err = pcall(push, conf, body)
        if not ok then
            core.log.error(plugin_name, ": ", res)
        elseif not res then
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

    local var = ctx.var

    local service_id = ctx.service_id
    if not service_id and ctx.matched_service then
        service_id = ctx.matched_service.id
    end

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
