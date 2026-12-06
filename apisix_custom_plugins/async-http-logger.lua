local bp_manager_mod = require("apisix.utils.batch-processor-manager")
local plugin         = require("apisix.plugin")
local log_util       = require("apisix.utils.log-util")
local core           = require("apisix.core")
local http           = require("resty.http")

local ipairs   = ipairs
local tonumber = tonumber
local ngx      = ngx
local math_floor = math.floor

local plugin_name = "async-http-logger"
local batch_processor_manager = bp_manager_mod.new(plugin_name)

local DEFAULT_MAX_BODY_BYTES = 524288

local schema = {
    type = "object",
    properties = {
        uri = core.schema.uri_def,
        auth_header = { type = "string" },
        timeout = { type = "integer", minimum = 1, default = 3 },
        include_req_headers = { type = "boolean", default = true },
        include_resp_headers = { type = "boolean", default = true },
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
    version = 0.1,
    priority = 410,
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
        return body:sub(1, max_len)
    end
    return body
end

local function build_log_entry(conf, ctx)
    local var = ctx.var

    local service_id = ctx.service_id
    if not service_id and ctx.matched_service then
        service_id = ctx.matched_service.id
    end

    local host = var.http_host or var.host or ""

    local entry = {
        request = {
            size = tonumber(var.content_length) or 0,
            method = var.request_method,
            uri = var.uri,
            querystring = ngx.req.get_uri_args(),
            url = var.scheme .. "://" .. host .. var.request_uri,
        },
        response = {
            size = tonumber(var.bytes_sent) or 0,
            status = tonumber(var.status) or 0,
        },
        apisix_latency = tonumber(var.apisix_latency) or 0,
        upstream_latency = tonumber(var.upstream_response_time) or 0,
        latency = (tonumber(var.request_time) or 0) * 1000,
        start_time = math_floor(ngx.req.start_time()),
        client_ip = var.remote_addr,
        upstream = var.upstream_addr or "unknown",
        service_id = service_id or "",
        route_id = ctx.route_id or "unknown",
    }

    if conf.include_req_headers then
        entry.request.headers = ngx.req.get_headers()
    end

    if conf.include_resp_headers then
        entry.response.headers = ngx.resp.get_headers()
    end

    if conf.include_req_body then
        entry.request.body = truncate(ctx.req_body or var.request_body,
            conf.max_req_body_bytes or DEFAULT_MAX_BODY_BYTES)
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

_M.access = log_util.check_and_read_req_body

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
