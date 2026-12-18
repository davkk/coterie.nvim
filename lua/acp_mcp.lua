local uv = vim.uv or vim.loop

local M = {}

local VERSIONS = { "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05" }
local MAX_BODY = 8 * 1024 * 1024
local SERVER_ID = "nvim-agent"

local function configured_harness_names()
    local raw = vim.g.coterie
    local names = {}
    if type(raw) ~= "table" then return names end
    for name, cmd in pairs(raw) do
        if type(name) == "string" and (type(cmd) == "table" or type(cmd) == "string") then names[#names + 1] = name end
    end
    table.sort(names)
    return names
end

local harness_names = configured_harness_names()

M.tools = {
    {
        name = "launch_agent_ui",
        description = "Open a named ACP agent session in a Neovim split. The worker runs natively as another ACP session; it can message and reply to other agents through this MCP server. Use list_harnesses to inspect available harnesses/models/effort, then send_agent, ask_agent, wait_agent, and read_agent.",
        inputSchema = {
            type = "object",
            properties = {
                name = { type = "string", pattern = "^[A-Za-z0-9_.-]+$" },
                harness = {
                    type = "string",
                    enum = #harness_names > 0 and harness_names or nil,
                    description = "Configured agent launcher key (see vim.g.coterie).",
                },
                model = { type = "string", description = "Optional model name or id; fuzzy-matched against the harness model option." },
                effort = { type = "string", description = "Optional effort/thought level; fuzzy-matched against the harness effort option." },
                cwd = { type = "string", description = "Optional working directory; defaults to the current Neovim directory." },
                prompt = {
                    type = "string",
                    description = "Optional initial task to send after the session starts.",
                },
            },
            required = { "name", "harness" },
            additionalProperties = false,
        },
    },
    {
        name = "list_harnesses",
        description = "List configured ACP harnesses with install status and known model/effort choices from active sessions. Use this to choose the best harness, model, and effort to spawn.",
        inputSchema = {
            type = "object",
            properties = vim.empty_dict(),
            additionalProperties = false,
        },
    },
    {
        name = "set_agent_model",
        description = "Request a model change in a running ACP session, even during an active turn. Reports confirmation when available. The harness controls when the model takes effect.",
        inputSchema = {
            type = "object",
            properties = {
                name = { type = "string", description = "Target agent name, session id, or token." },
                model = { type = "string", description = "Model name or id matched against the harness's advertised choices." },
            },
            required = { "name", "model" },
            additionalProperties = false,
        },
    },
    {
        name = "send_agent",
        description = "Send a task or reply by agent name or session id without waiting for a reply. Steers an active turn when supported and queues the message if steering is unavailable. Sender identity is attached automatically.",
        inputSchema = {
            type = "object",
            properties = {
                name = { type = "string", description = "Target agent name, session id, or token." },
                message = { type = "string" },
            },
            required = { "name", "message" },
            additionalProperties = false,
        },
    },
    {
        name = "ask_agent",
        description = "Send a message to another ACP agent session, wait for its turn to finish, and return its reply directly.",
        inputSchema = {
            type = "object",
            properties = {
                name = { type = "string", description = "Target agent name, session id, or token." },
                message = { type = "string" },
                timeout_seconds = { type = "number", description = "Maximum wait; defaults to 600." },
            },
            required = { "name", "message" },
            additionalProperties = false,
        },
    },
    {
        name = "wait_agent",
        description = "Wait until named ACP agent sessions finish their current turns and queues. With no names, waits for all named workers.",
        inputSchema = {
            type = "object",
            properties = {
                names = { type = "array", items = { type = "string" } },
                any = { type = "boolean", description = "Return when any listed worker becomes idle." },
                timeout_seconds = { type = "number", description = "Maximum wait time; defaults to 600." },
            },
            additionalProperties = false,
        },
    },
    {
        name = "read_agent",
        description = "Read the latest reply and status from a named ACP agent session.",
        inputSchema = {
            type = "object",
            properties = {
                name = { type = "string", pattern = "^[A-Za-z0-9_.-]+$" },
                all = { type = "boolean", description = "Return the full transcript instead of the latest reply." },
            },
            required = { "name" },
            additionalProperties = false,
        },
    },
    {
        name = "list_agents",
        description = "List ACP agent sessions with their names/ids, working/idle status, model, effort, parent, background tasks, and session IDs. The caller is marked as (you).",
        inputSchema = {
            type = "object",
            properties = vim.empty_dict(),
            additionalProperties = false,
        },
    },
    {
        name = "stop_agent",
        description = "Stop a named ACP worker session and close its split.",
        inputSchema = {
            type = "object",
            properties = {
                name = { type = "string", pattern = "^[A-Za-z0-9_.-]+$" },
            },
            required = { "name" },
            additionalProperties = false,
        },
    },
}

local function normalize_tool_response(response)
    if type(response) == "table" and response.content then
        return response
    elseif type(response) == "table" and (response.text or response.isError) then
        return {
            content = { { type = "text", text = tostring(response.text or "") } },
            isError = response.isError == true,
        }
    end
    return {
        content = { { type = "text", text = tostring(response or "") } },
        isError = false,
    }
end

local function jsonrpc_response(msg, ctx)
    local method = msg.method
    if type(method) ~= "string" then
        if msg.id ~= nil then
            return { jsonrpc = "2.0", id = msg.id, error = { code = -32600, message = "Invalid request" } }
        end
        return nil
    end
    if msg.id == nil then
        -- Notifications need no reply, but initialize notifications are still valid.
        if method == "notifications/initialized" or method == "initialized" then return nil end
        return nil
    end
    local params = type(msg.params) == "table" and msg.params or {}
    local result, err
    if method == "initialize" then
        local requested = params.protocolVersion
        local version = vim.list_contains(VERSIONS, requested) and requested or VERSIONS[1]
        result = {
            protocolVersion = version,
            capabilities = { tools = vim.empty_dict() },
            serverInfo = { name = SERVER_ID, version = "0.2.0" },
            instructions = table.concat({
                "The nvim_agent MCP tools manage named ACP sessions in Neovim splits.",
                "Use list_harnesses to inspect configured harnesses and known model/effort choices;",
                "launch_agent_ui spawns a named worker with optional model and effort;",
                "set_agent_model requests a model change in a running session;",
                "send_agent and ask_agent message any agent by name or session id;",
                "wait_agent, read_agent, list_agents, and stop_agent manage work.",
            }, " "),
        }
    elseif method == "ping" then
        result = vim.empty_dict()
    elseif method == "tools/list" then
        result = { tools = M.tools }
    elseif method == "tools/call" then
        local name = params.name
        local arguments = type(params.arguments) == "table" and params.arguments or {}
        local ok, acp = pcall(require, "acp")
        if not ok or type(acp.mcp_tool) ~= "function" then
            err = { code = -32603, message = "ACP MCP bridge is not ready" }
        else
            local called, response = pcall(acp.mcp_tool, name, arguments, ctx)
            if not called then
                err = { code = -32603, message = tostring(response) }
            else
                result = normalize_tool_response(response)
            end
        end
    else
        err = { code = -32601, message = "Method not found: " .. method }
    end
    if err then return { jsonrpc = "2.0", id = msg.id, error = err } end
    return { jsonrpc = "2.0", id = msg.id, result = result }
end

local function call_tool_async(params, ctx, respond)
    local name = params.name
    local arguments = type(params.arguments) == "table" and params.arguments or {}
    local ok, acp = pcall(require, "acp")
    if not ok or type(acp.mcp_tool) ~= "function" then
        respond(nil, { code = -32603, message = "ACP MCP bridge is not ready" })
        return
    end
    local answered = false
    local function deliver(response)
        if answered then return end
        answered = true
        respond(normalize_tool_response(response), nil)
    end
    local called, response, pending = pcall(acp.mcp_tool, name, arguments, ctx, function(resp)
        deliver(resp)
    end)
    if not called then
        if answered then return end
        answered = true
        respond(nil, { code = -32603, message = tostring(response) })
        return
    end
    if not pending then deliver(response) end
end

local function jsonrpc_async(msg, ctx, respond)
    if type(msg) ~= "table" then
        respond { jsonrpc = "2.0", id = vim.NIL, error = { code = -32600, message = "Invalid request" } }
        return
    end
    local method = msg.method
    if type(method) ~= "string" then
        if msg.id ~= nil then
            respond { jsonrpc = "2.0", id = msg.id, error = { code = -32600, message = "Invalid request" } }
        end
        return
    end
    if msg.id == nil then
        respond(nil)
        return
    end
    if method == "tools/call" then
        local params = type(msg.params) == "table" and msg.params or {}
        call_tool_async(params, ctx, function(result, err)
            if err then
                respond { jsonrpc = "2.0", id = msg.id, error = err }
            else
                respond { jsonrpc = "2.0", id = msg.id, result = result }
            end
        end)
    else
        respond(jsonrpc_response(msg, ctx))
    end
end

local function handle_message(msg, ctx)
    if type(msg) ~= "table" then
        return { jsonrpc = "2.0", id = vim.NIL, error = { code = -32600, message = "Invalid request" } }
    end
    if msg.method then return jsonrpc_response(msg, ctx) end
    return nil
end

local function handle_payload(text, ctx)
    local ok, decoded = pcall(vim.json.decode, text)
    if not ok then return { jsonrpc = "2.0", id = vim.NIL, error = { code = -32700, message = "Parse error" } } end
    if type(decoded) == "table" and vim.islist(decoded) then
        local responses = {}
        for _, item in ipairs(decoded) do
            local response = handle_message(item, ctx)
            if response then responses[#responses + 1] = response end
        end
        if #responses == 0 then return nil end
        return responses
    end
    return handle_message(decoded, ctx)
end

local function handle_message_async(msg, ctx, respond)
    if type(msg) ~= "table" then
        respond { jsonrpc = "2.0", id = vim.NIL, error = { code = -32600, message = "Invalid request" } }
        return
    end
    if msg.method then
        jsonrpc_async(msg, ctx, respond)
    else
        respond(nil)
    end
end

local function handle_payload_async(text, ctx, respond)
    local ok, decoded = pcall(vim.json.decode, text)
    if not ok then
        respond { jsonrpc = "2.0", id = vim.NIL, error = { code = -32700, message = "Parse error" } }
        return
    end
    if type(decoded) == "table" and vim.islist(decoded) then
        if #decoded == 0 then
            respond(nil)
            return
        end
        local responses, done = {}, {}
        local remaining = #decoded
        for i, item in ipairs(decoded) do
            handle_message_async(item, ctx, function(response)
                if done[i] then return end
                done[i] = true
                responses[i] = response
                remaining = remaining - 1
                if remaining == 0 then
                    local out = {}
                    for j = 1, #decoded do
                        if responses[j] then out[#out + 1] = responses[j] end
                    end
                    respond(#out == 0 and nil or out)
                end
            end)
        end
    else
        handle_message_async(decoded, ctx, respond)
    end
end

local function encode_response(response)
    if response == nil then return nil end
    local ok, encoded = pcall(vim.json.encode, response)
    if not ok then return nil end
    return encoded
end

function M.handle_rpc_line(line, session_token)
    local ctx = nil
    if type(session_token) == "string" and session_token ~= "" then
        ctx = { session_token = session_token }
    end
    local response = handle_payload(line, ctx)
    return encode_response(response)
end

function M.handle_acp_message(method, params, ctx, respond)
    if respond then
        if method == "initialize" then
            respond(jsonrpc_response({ id = 0, method = "initialize", params = params }, ctx).result, nil)
        elseif method == "tools/list" then
            respond({ tools = M.tools }, nil)
        elseif method == "tools/call" then
            local p = type(params) == "table" and params or {}
            call_tool_async(p, ctx, respond)
        elseif method == "ping" then
            respond(vim.empty_dict(), nil)
        else
            respond(nil, { code = -32601, message = "Method not found: " .. tostring(method) })
        end
        return
    end
    if method == "initialize" then
        return jsonrpc_response({ id = 0, method = "initialize", params = params }, ctx).result
    elseif method == "tools/list" then
        return { tools = M.tools }
    elseif method == "tools/call" then
        local response = jsonrpc_response({ id = 0, method = "tools/call", params = params }, ctx)
        if response.error then return nil, { code = response.error.code, message = response.error.message } end
        return response.result
    elseif method == "ping" then
        return vim.empty_dict()
    end
    return nil, { code = -32601, message = "Method not found: " .. tostring(method) }
end

local http_server = nil
local http_url = nil
local http_clients = {}

local function close_http_client(client)
    http_clients[client] = nil
    if not client:is_closing() then pcall(client.close, client) end
end

local function http_reason(code)
    if code == 200 then return "OK" end
    if code == 202 then return "Accepted" end
    if code == 204 then return "No Content" end
    if code == 400 then return "Bad Request" end
    if code == 404 then return "Not Found" end
    if code == 405 then return "Method Not Allowed" end
    if code == 413 then return "Payload Too Large" end
    return "OK"
end

local function http_send(client, code, body, content_type)
    body = body or ""
    local lines = {
        ("HTTP/1.1 %d %s"):format(code, http_reason(code)),
        "Connection: close",
        "Content-Length: " .. #body,
    }
    if content_type and body ~= "" then lines[#lines + 1] = "Content-Type: " .. content_type end
    local response = table.concat(lines, "\r\n") .. "\r\n\r\n" .. body
    if client:is_closing() then return end
    client:write(response, function()
        if client:is_closing() then
            close_http_client(client)
            return
        end
        client:shutdown(function() close_http_client(client) end)
    end)
end

local function decode_chunked(data, start)
    local parts = {}
    local pos = start
    while true do
        local line_end = data:find("\r\n", pos, true)
        if not line_end then return nil end
        local hex = data:sub(pos, line_end - 1):match "^%s*(%x+)"
        if not hex then return nil, nil, "invalid chunk size" end
        local size = tonumber(hex, 16)
        local body_start = line_end + 2
        if size == 0 then
            local term = data:find("\r\n", body_start, true)
            if not term then return nil end
            return table.concat(parts), term + 2
        end
        if #data < body_start + size - 1 + 2 then return nil end
        parts[#parts + 1] = data:sub(body_start, body_start + size - 1)
        pos = body_start + size + 2
    end
end

local function parse_http_request(data)
    local header_end = data:find("\r\n\r\n", 1, true)
    if not header_end then
        if #data > 65536 then return nil, 413 end
        return nil
    end
    local head = data:sub(1, header_end - 1)
    local first, rest = head:match "^([^\r\n]*)\r\n?(.*)$"
    if not first then return nil, 400 end
    local method, target = first:match "^(%u+) (%S+)"
    if not method then return nil, 400 end
    local headers = {}
    for line in vim.gsplit(rest, "\r\n", { plain = true }) do
        local key, value = line:match "^([^:]+):%s*(.-)%s*$"
        if key then headers[key:lower()] = value end
    end
    local body_start = header_end + 4
    local body
    local consumed
    local te = (headers["transfer-encoding"] or ""):lower()
    if te:find("chunked", 1, true) then
        local err
        body, consumed, err = decode_chunked(data, body_start)
        if err then return nil, 400 end
        if not body then return nil end
    else
        local length = tonumber(headers["content-length"] or "0") or 0
        if length > MAX_BODY then return nil, 413 end
        if #data < body_start + length - 1 then return nil end
        body = data:sub(body_start, body_start + length - 1)
        consumed = body_start + length - 1
    end
    local session = target:match "[?&]session=([^&#]+)"
    return {
        method = method,
        target = target,
        session = session,
        headers = headers,
        body = body,
        consumed = consumed,
    }
end

local function handle_http_connection(client)
    local buf = ""
    local done = false
    client:read_start(function(err, chunk)
        if done then return end
        if err then
            done = true
            close_http_client(client)
            return
        end
        if chunk then
            buf = buf .. chunk
            if #buf > MAX_BODY + 65536 then
                done = true
                http_send(client, 413, "Payload too large", "text/plain")
                return
            end
            local request, status = parse_http_request(buf)
            if not request then
                if status then
                    done = true
                    http_send(client, status, "Bad request", "text/plain")
                end
                return
            end
            done = true
            if request.method == "POST" then
                vim.schedule(function()
                    local ctx = request.session and { session_token = request.session } or nil
                    local answered = false
                    local function respond(response)
                        if answered then return end
                        answered = true
                        if response == nil then
                            http_send(client, 202, "", nil)
                        else
                            local encoded = encode_response(response)
                            if not encoded then
                                http_send(client, 400, "Could not encode response", "text/plain")
                            else
                                http_send(client, 200, encoded, "application/json")
                            end
                        end
                    end
                    local ok, err = pcall(handle_payload_async, request.body or "", ctx, respond)
                    if not ok then
                        if not answered then
                            answered = true
                            http_send(client, 500, "MCP handler error", "text/plain")
                        end
                        vim.notify("ACP MCP handler error: " .. tostring(err), vim.log.levels.ERROR)
                    end
                end)
            elseif request.method == "GET" then
                http_send(client, 405, "Method not allowed", "text/plain")
            elseif request.method == "DELETE" then
                http_send(client, 204, "", nil)
            elseif request.method == "OPTIONS" then
                http_send(client, 204, "", nil)
            else
                http_send(client, 405, "Method not allowed", "text/plain")
            end
        else
            done = true
            close_http_client(client)
        end
    end)
end

local function url_encode(value)
    return (tostring(value):gsub("([^%w%-%._~])", function(ch)
        return ("%%%02X"):format(string.byte(ch))
    end))
end

function M.http_url_for(session_token)
    local base = M.ensure_http()
    if not base then return nil end
    if type(session_token) == "string" and session_token ~= "" then
        return base .. "?session=" .. url_encode(session_token)
    end
    return base
end

function M.ensure_http()
    if http_server then return http_url end
    local server = uv.new_tcp()
    if not server then return nil end
    local ok, err = server:bind("127.0.0.1", 0)
    if not ok then
        pcall(server.close, server)
        return nil
    end
    local addr = server:getsockname()
    local port = type(addr) == "table" and addr.port or nil
    if not port then
        pcall(server.close, server)
        return nil
    end
    local listening, listen_err = server:listen(128, function(listen_err2)
        if listen_err2 then return end
        local client = uv.new_tcp()
        if not client then return end
        local accepted = server:accept(client)
        if not accepted then
            pcall(client.close, client)
            return
        end
        http_clients[client] = true
        handle_http_connection(client)
    end)
    if not listening then
        pcall(server.close, server)
        return nil
    end
    http_server = server
    http_url = ("http://127.0.0.1:%d/mcp"):format(port)
    return http_url
end

function M.stop_http()
    if http_server then
        pcall(http_server.close, http_server)
        http_server = nil
    end
    for client in pairs(http_clients) do
        if not client:is_closing() then pcall(client.close, client) end
    end
    http_clients = {}
    http_url = nil
end

function M.stdio_server(session_token)
    local info = debug.getinfo(1, "S")
    local source = info and info.source or ""
    local path = source:match "^@(.*/lua/)acp_mcp%.lua$"
    if not path then return nil end
    local bridge = path .. "acp_mcp_stdio.lua"
    if vim.fn.filereadable(bridge) ~= 1 then return nil end
    local env = {
        { name = "NVIM", value = vim.v.servername },
    }
    local url = M.http_url_for(session_token)
    if url then env[#env + 1] = { name = "COTERIE_MCP_URL", value = url } end
    if type(session_token) == "string" and session_token ~= "" then
        env[#env + 1] = { name = "COTERIE_SESSION_TOKEN", value = session_token }
    end
    return {
        name = "nvim_agent",
        command = vim.v.progpath ~= "" and vim.v.progpath or vim.fn.exepath "nvim",
        args = { "--headless", "-u", "NONE", "-n", "-l", bridge },
        env = env,
    }
end

M.server_id = SERVER_ID
M.versions = VERSIONS

return M
