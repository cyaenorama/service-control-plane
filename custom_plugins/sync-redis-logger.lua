local core        = require("apisix.core")
local redis       = require("resty.redis")

local ngx         = ngx
local type        = type
local tonumber    = tonumber

local plugin_name = "sync-redis-logger"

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
    },
    encrypt_fields = { "redis_password" },
    required = { "redis_host" },
}

local _M = {
    version = 0.1,
    priority = 409,
    name = plugin_name,
    schema = schema,
}

function _M.check_schema(conf)
    return core.schema.check(schema, conf)
end

local function push(conf, body)
    local red = redis:new()
    red:set_timeout(conf.redis_timeout)

    local db = conf.redis_database or 0
    local ok, err = red:connect(conf.redis_host, conf.redis_port, {
        ssl = conf.redis_ssl,
        ssl_verify = conf.redis_ssl_verify,
        -- separate pools per host/port/db, since SELECT is per connection
        pool = conf.redis_host .. ":" .. conf.redis_port .. ":" .. db,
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
local function send(premature, conf, body)
    if premature then
        return
    end

    local ok, err = push(conf, body)
    if not ok then
        core.log.error(plugin_name, ": ", err)
    end
end

function _M.log(conf, ctx)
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

    -- One Redis write per request, fired right away: no batching, no retries.
    local ok, terr = ngx.timer.at(0, send, conf, body)
    if not ok then
        core.log.error(plugin_name, ": failed to create timer: ", terr)
    end
end

return _M
