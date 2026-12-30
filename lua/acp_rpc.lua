local M = {}

---@alias Coterie.Tool
---| "list_agents"
---| "list_harnesses"
---| "launch_agent_ui"
---| "set_agent_model"
---| "send_agent"
---| "ask_agent"
---| "wait_agent"
---| "read_agent"
---| "stop_agent"

---@class Coterie.ToolArgs
---@field name? string
---@field names? string[]
---@field harness? string
---@field cwd? string
---@field prompt? string
---@field model? string
---@field effort? string
---@field message? string
---@field request_id? string
---@field timeout_seconds? number
---@field any? boolean
---@field all? boolean

---@class Coterie.ToolResult
---@field text string
---@field isError boolean

---@class Coterie.RpcContext
---@field session_token string
---@field take_peer_messages? fun(): string[]?

local uv = vim.uv
local jobs = {}
local address
local clients = {}
local MAX_REQUEST = 4 * 1024 * 1024

M.help = 'Run Lua with nvim -l "$COTERIE_CLIENT" on stdin or as an argument. Try list_agents().'

local function dispatch(raw, client, reply)
    local request = vim.json.decode(raw)
    local job = assert(jobs[request.key], "Expired Coterie client")
    local tool, args = request.tool, request.args
    assert(type(tool) == "string" and type(args) == "table", "Invalid request")
    local ctx = { session_token = job.token }
    local function finish(result)
        if not clients[client] then return end
        if jobs[request.key] ~= job then return reply { error = "Expired Coterie client" } end
        reply {
            value = result.text,
            error = result.isError and result.text or nil,
            peer_messages = ctx.take_peer_messages and ctx.take_peer_messages(),
        }
    end
    local result, pending = require("acp").agent_tool(tool, args, ctx, finish)
    if not pending then finish(result) end
end

local function serve(client)
    local timer = uv.new_timer()
    clients[client] = true
    local function close()
        if not clients[client] then return end
        clients[client] = nil
        timer:close()
        client:close()
    end
    timer:start(10000, 0, close)
    local chunks, size, received, sent = {}, 0, false, false
    local function reply(result)
        if sent or not clients[client] then return end
        sent = true
        local ok, data = pcall(vim.json.encode, result)
        if not ok then data = '{"error":"Cannot encode Coterie response"}' end
        if not client:write(data, close) then close() end
    end
    client:read_start(function(err, chunk)
        if err or not chunk or received then return close() end
        size = size + #chunk
        if size > MAX_REQUEST then return close() end
        chunks[#chunks + 1] = chunk
        if chunk:sub(-1) ~= "\n" then return end
        received = true
        timer:start(3610000, 0, close)
        vim.schedule(function()
            if not clients[client] then return end
            local ok, message = pcall(dispatch, table.concat(chunks), client, reply)
            if not ok then reply { error = tostring(message) } end
        end)
    end)
end

local function listen()
    local path = vim.fn.tempname()
    local server = assert(uv.new_pipe(false))
    local bound, reason = server:bind(path)
    if bound then
        bound, reason = server:listen(32, function(err)
            if err then return end
            local client = uv.new_pipe(false)
            if not client then return end
            if not server:accept(client) or vim.tbl_count(clients) >= 32 then return client:close() end
            serve(client)
        end)
    end
    if not bound then
        server:close()
        error(reason)
    end
    return path
end

function M.job_env(session_token)
    address = address or listen()
    local key = vim.base64.encode(assert(uv.random(24)))
    jobs[key] = { token = session_token }
    return {
        NVIM = "",
        NVIM_LISTEN_ADDRESS = "",
        COTERIE_HELP = M.help,
        COTERIE_PIPE = address,
        COTERIE_KEY = key,
        COTERIE_SESSION_TOKEN = session_token,
        COTERIE_CLIENT = vim.api.nvim_get_runtime_file("scripts/coterie.lua", false)[1],
    }, function() jobs[key] = nil end
end

return M
