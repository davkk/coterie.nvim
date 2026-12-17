local M = {}

local pending = {}
local request_seq = 0
local cached_address = nil
local RESULT_TTL_MS = 300000

local function mcp_module()
    local ok, mcp = pcall(require, "acp_mcp")
    if ok and type(mcp) == "table" then return mcp end
end

function M.server_address()
    if type(vim.v.servername) == "string" and vim.v.servername ~= "" then return vim.v.servername end
    if cached_address then return cached_address end
    local ok, address = pcall(vim.fn.serverstart)
    if ok and type(address) == "string" and address ~= "" then
        cached_address = address
        return address
    end
end

function M.cli_path()
    local info = debug.getinfo(1, "S")
    local source = info and info.source or ""
    local path = source:match "^@(.*/lua/)acp_rpc%.lua$"
    if not path then return nil end
    local cli = path:gsub("lua/$", "") .. "bin/nvim-agent-rpc"
    if vim.fn.filereadable(cli) == 1 then return cli end
end

function M.job_env(session_token, session_name)
    local env = {}
    local address = M.server_address()
    if address then
        env.COTERIE_RPC_SOCKET = address
        env.NVIM = address
    end
    if type(session_token) == "string" and session_token ~= "" then
        env.COTERIE_SESSION_TOKEN = session_token
        local address_name = type(session_name) == "string" and session_name ~= "" and session_name or session_token
        env.COTERIE_SESSION_ADDRESS = address_name
    end
    local cli = M.cli_path()
    if cli then env.COTERIE_RPC_CLI = cli end
    return env
end

local function decode_result(result, err)
    if err then
        local message = type(err) == "table" and (err.message or vim.inspect(err)) or tostring(err)
        return { isError = true, text = tostring(message) }
    end
    if type(result) ~= "table" then return { isError = false, text = tostring(result or "") } end
    local parts = {}
    if type(result.content) == "table" then
        for _, item in ipairs(result.content) do
            if type(item) == "table" and item.type == "text" then parts[#parts + 1] = tostring(item.text or "") end
        end
    end
    local text = #parts > 0 and table.concat(parts, "\n") or tostring(result.text or "")
    return { isError = result.isError == true, text = text }
end

function M.call_tool(tool, args, session_token)
    args = type(args) == "table" and args or {}
    local mcp = mcp_module()
    if not mcp or type(mcp.handle_acp_message) ~= "function" then
        return { status = "done", isError = true, text = "ACP RPC bridge is not available." }
    end
    request_seq = request_seq + 1
    local id = ("%d-%d"):format(vim.fn.getpid(), request_seq)
    local entry = { done = false }
    pending[id] = entry
    local responded = false
    local function schedule_cleanup()
        vim.defer_fn(function()
            if pending[id] == entry then pending[id] = nil end
        end, RESULT_TTL_MS)
    end
    local function finish(result, err)
        if responded then return end
        responded = true
        entry.result = decode_result(result, err)
        entry.done = true
        schedule_cleanup()
    end
    local ctx = type(session_token) == "string" and session_token ~= "" and { session_token = session_token } or nil
    local ok, err = pcall(mcp.handle_acp_message, "tools/call", {
        name = tool,
        arguments = args,
    }, ctx, finish)
    if not ok then finish(nil, { code = -32603, message = tostring(err) }) end
    if entry.done then
        if pending[id] == entry then pending[id] = nil end
        return { status = "done", isError = entry.result.isError, text = entry.result.text }
    end
    return { status = "pending", id = id }
end

function M.poll(id)
    if type(id) ~= "string" then return { status = "error", isError = true, text = "invalid request id" } end
    local entry = pending[id]
    if not entry then return { status = "error", isError = true, text = "request expired or not found" } end
    if not entry.done then return { status = "pending" } end
    pending[id] = nil
    return { status = "done", isError = entry.result.isError, text = entry.result.text }
end

return M
