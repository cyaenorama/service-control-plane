local bp_manager_mod = require("apisix.utils.batch-processor-manager")
local plugin         = require("apisix.plugin")
local log_util       = require("apisix.utils.log-util")
local core           = require("apisix.core")
local http           = require("resty.http")

local ipairs       = ipairs
local pairs        = pairs
local tonumber     = tonumber
local setmetatable = setmetatable
local type         = type
local io_open      = io.open
local ngx          = ngx
local math_floor   = math.floor
local str_lower    = string.lower
local str_gmatch   = string.gmatch
local str_sub      = string.sub

local plugin_name = "async-http-logger"
local batch_processor_manager = bp_manager_mod.new(plugin_name)

local DEFAULT_MAX_BODY_BYTES = 524288
local REDACTED = "[REDACTED]"

local schema = {
    type = "object",
    properties = {
        uri = core.schema.uri_def,
        auth_header = { type = "string" },
        timeout = { type = "integer", minimum = 1, default = 3 },
        include_req_headers = { type = "boolean", default = true },
        include_resp_headers = { type = "boolean", default = true },
        -- Header values replaced with "[REDACTED]" in the log entry
        -- (case-insensitive). Set to [] to log every header as is.
        redact_headers = {
            type = "array",
            items = { type = "string", minLength = 1 },
            uniqueItems = true,
            default = { "authorization", "proxy-authorization", "apikey",
                        "x-api-key", "cookie", "set-cookie" },
        },
        include_req_body = { type = "boolean", default = false },
        include_resp_body = { type = "boolean", default = false },
        max_req_body_bytes = { type = "integer", minimum = 1, default = DEFAULT_MAX_BODY_BYTES },
        max_resp_body_bytes = { type = "integer", minimum = 1, default = DEFAULT_MAX_BODY_BYTES },
        concat_method = { type = "string", default = "json", enum = { "json", "new_line" } },
        ssl_verify = { type = "boolean", default = false },
    },
    encrypt_fields = { "auth_header" },
    required = { "uri" }
}

local metadata_schema = {
    type = "object",
    properties = {
        max_pending_entries = { type = "integer", minimum = 1 },
    },
}

local _M = {
    version = 0.2,
    -- Unique among built-ins (410 is http-logger).
    priority = 416,
    name = plugin_name,
    schema = batch_processor_manager:wrap_schema(schema),
    metadata_schema = metadata_schema,
}

function _M.check_schema(conf, schema_type)
    if schema_type == core.schema.TYPE_METADATA then
        return core.schema.check(metadata_schema, conf)
    end

    core.utils.check_https({ "uri" }, conf, plugin_name)
    core.utils.check_tls_bool({ "ssl_verify" }, conf, plugin_name)

    local ok, err = core.schema.check(schema, conf)
    if not ok then
        return nil, err
    end
    return log_util.check_log_schema(conf)
end

---------------------------------------------------------------------------
-- Sending
---------------------------------------------------------------------------

-- Runs inside the batch processor's own timer, so cosockets are available
-- and no extra ngx.timer.at is needed. Returning (false, err) lets the
-- batch processor apply its retry policy (max_retry_count / retry_delay).
local function send_batch(conf, body)
    local httpc = http.new()
    httpc:set_timeout(conf.timeout * 1000)

    local headers = {
        ["Content-Type"] = conf.concat_method == "json" and "application/json" or "text/plain",
    }
    if conf.auth_header and conf.auth_header ~= "" then
        headers["Authorization"] = conf.auth_header
    end

    -- request_uri handles URL parsing, connect, TLS handshake, reading the
    -- response body and returning the connection to the keepalive pool.
    local res, err = httpc:request_uri(conf.uri, {
        method = "POST",
        body = body,
        headers = headers,
        ssl_verify = conf.ssl_verify,
    })

    if not res then
        return false, "request to " .. conf.uri .. " failed: " .. (err or "unknown error")
    end

    if res.status >= 300 then
        return false, "server " .. conf.uri .. " returned status " .. res.status
    end

    return true
end

local function encode_batch(conf, entries, batch_max_size)
    if conf.concat_method == "json" then
        return core.json.encode(batch_max_size == 1 and entries[1] or entries)
    end

    -- new_line
    if batch_max_size == 1 then
        return core.json.encode(entries[1])
    end

    local lines = core.table.new(#entries, 0)
    for i, e in ipairs(entries) do
        local line, err = core.json.encode(e)
        if not line then
            return nil, err
        end
        lines[i] = line
    end
    return core.table.concat(lines, "\n")
end

---------------------------------------------------------------------------
-- Log entry
---------------------------------------------------------------------------

local function truncate(body, max_len)
    if body and #body > max_len then
        return str_sub(body, 1, max_len)
    end
    return body
end

-- Request body, at most max_bytes. Small bodies are in memory; larger ones are
-- spooled by nginx to a temp file ($request_body is empty then), so read the
-- file. Same approach as get_request_body() in apisix/utils/log-util.lua.
-- Runs in the access phase: the body APIs are not all usable in the log phase.
local function read_req_body(max_bytes)
    local body = ngx.req.get_body_data()
    if body then
        return truncate(body, max_bytes)
    end

    local file_name = ngx.req.get_body_file()
    if not file_name then
        return nil
    end

    local f, err = io_open(file_name, "r")
    if not f then
        core.log.warn(plugin_name, ": failed to open request body file: ", err)
        return nil
    end
    body = f:read(max_bytes)
    f:close()
    return body
end

-- Latencies in ms. $upstream_response_time is in seconds and holds one value
-- per upstream attempt ("0.010, 0.020" after a retry; "-" if none was timed),
-- so sum the attempts. Same idea as latency_details_in_ms() in log-util, which
-- breaks on retries because it multiplies the raw string.
local function latencies_ms(ctx)
    local total = (ngx.now() - ngx.req.start_time()) * 1000

    local raw = ctx.var.upstream_response_time
    if not raw or raw == "" then
        return total, 0, total
    end

    local upstream = 0
    for num in str_gmatch(raw, "[%d%.]+") do
        upstream = upstream + (tonumber(num) or 0)
    end
    upstream = upstream * 1000

    local apisix = total - upstream
    -- nginx measures these with different clocks, so this can dip below 0.
    if apisix < 0 then
        apisix = 0
    end
    return total, upstream, apisix
end

-- Lowercased lookup set of redact_headers, cached per plugin conf.
local redact_sets = setmetatable({}, { __mode = "k" })

local function redact_set(conf)
    local set = redact_sets[conf]
    if not set then
        set = {}
        for _, name in ipairs(conf.redact_headers or {}) do
            set[str_lower(name)] = true
        end
        redact_sets[conf] = set
    end
    return set
end

-- ngx.req.get_headers()/ngx.resp.get_headers() return lowercased names.
local function redact(headers, set)
    if type(headers) ~= "table" then
        return headers
    end
    for name in pairs(headers) do
        if set[str_lower(name)] then
            headers[name] = REDACTED
        end
    end
    return headers
end

local function build_log_entry(conf, ctx)
    local var = ctx.var

    local service_id = ctx.service_id
    if not service_id and ctx.matched_service then
        service_id = ctx.matched_service.id
    end

    local host = var.http_host or var.host or ""
    local latency, upstream_latency, apisix_latency = latencies_ms(ctx)

    local entry = {
        request = {
            -- full request size (line + headers + body), like http-logger
            size = tonumber(var.request_length) or 0,
            method = var.request_method,
            uri = var.uri,
            querystring = ngx.req.get_uri_args(),
            url = var.scheme .. "://" .. host .. var.request_uri,
        },
        response = {
            size = tonumber(var.bytes_sent) or 0,
            status = tonumber(var.status) or 0,
        },
        latency = latency,
        upstream_latency = upstream_latency,
        apisix_latency = apisix_latency,
        start_time = math_floor(ngx.req.start_time() * 1000), -- ms since epoch
        client_ip = var.remote_addr,
        upstream = var.upstream_addr or "unknown",
        service_id = service_id or "",
        route_id = ctx.route_id or "unknown",
    }

    local set = redact_set(conf)
    if conf.include_req_headers then
        entry.request.headers = redact(ngx.req.get_headers(), set)
    end

    if conf.include_resp_headers then
        entry.response.headers = redact(ngx.resp.get_headers(), set)
    end

    if conf.include_req_body then
        entry.request.body = ctx.async_http_logger_req_body
    end

    if conf.include_resp_body then
        entry.response.body = truncate(ctx.resp_body,
            conf.max_resp_body_bytes or DEFAULT_MAX_BODY_BYTES)
    end

    return entry
end

---------------------------------------------------------------------------
-- Plugin phases
---------------------------------------------------------------------------

function _M.access(conf, ctx)
    -- Reads the body if include_req_body is set and include_req_body_expr
    -- (if any) matches; otherwise no body is available below.
    log_util.check_and_read_req_body(conf, ctx)
    if conf.include_req_body then
        ctx.async_http_logger_req_body = read_req_body(
            conf.max_req_body_bytes or DEFAULT_MAX_BODY_BYTES)
    end
end

function _M.body_filter(conf, ctx)
    log_util.collect_body(conf, ctx)
end

function _M.log(conf, ctx)
    local metadata = plugin.plugin_metadata(plugin_name)
    local max_pending_entries = metadata and metadata.value and metadata.value.max_pending_entries or nil

    local entry = build_log_entry(conf, ctx)

    if batch_processor_manager:add_entry(conf, entry, max_pending_entries) then
        return
    end

    local function process(entries, batch_max_size)
        local data, err = encode_batch(conf, entries, batch_max_size)
        if not data then
            return false, "error encoding data: " .. (err or "unknown error")
        end
        return send_batch(conf, data)
    end

    batch_processor_manager:add_entry_to_new_processor(conf, entry, ctx, process, max_pending_entries)
end

return _M
