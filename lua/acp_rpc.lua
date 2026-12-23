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
---@field timeout_seconds? number
---@field any? boolean
---@field all? boolean

---@class Coterie.ToolResult
---@field text string
---@field isError boolean

---@class Coterie.Completed : Coterie.ToolResult
---@field status "done"

---@alias Coterie.Pending { status: "pending", id: string }
---@alias Coterie.PollError { status: "error", isError: true, text: string }

---@type table<string, { done: boolean, result?: Coterie.ToolResult }>
local pending = {}
local request_seq = 0
local cached_address = nil
local RESULT_TTL_MS = 300000

function M.server_address()
    if type(vim.v.servername) == "string" and vim.v.servername ~= "" then return vim.v.servername end
    if cached_address then return cached_address end
    local ok, address = pcall(vim.fn.serverstart)
    if ok and type(address) == "string" and address ~= "" then
        cached_address = address
        return address
    end
end

---@param session_token string
---@return { NVIM: string?, COTERIE_SESSION_TOKEN: string, COTERIE_CLIENT: string? }
function M.job_env(session_token)
    return {
        NVIM = M.server_address(),
        COTERIE_SESSION_TOKEN = session_token,
        COTERIE_CLIENT = vim.api.nvim_get_runtime_file("scripts/coterie.lua", false)[1],
    }
end

---@return Coterie.ToolResult
local function normalize_result(result, err)
    if err then
        local message = type(err) == "table" and (err.message or vim.inspect(err)) or tostring(err)
        return { isError = true, text = tostring(message) }
    end
    if type(result) == "table" then
        return { isError = result.isError == true, text = tostring(result.text or "") }
    end
    return { isError = false, text = tostring(result or "") }
end

---@param tool Coterie.Tool
---@param args? Coterie.ToolArgs
---@param session_token? string
---@return Coterie.Completed | Coterie.Pending
function M.call_tool(tool, args, session_token)
    args = type(args) == "table" and args or {}
    local ok_acp, acp = pcall(require, "acp")
    if not ok_acp or type(acp.agent_tool) ~= "function" then
        return { status = "done", isError = true, text = "ACP RPC bridge is not ready." }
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
        entry.result = normalize_result(result, err)
        entry.done = true
        schedule_cleanup()
    end
    local ctx = type(session_token) == "string" and session_token ~= "" and { session_token = session_token } or nil
    local called, response, is_pending = pcall(acp.agent_tool, tool, args, ctx, function(resp)
        finish(resp, nil)
    end)
    if not called then
        finish(nil, response)
    elseif not is_pending then
        finish(response, nil)
    end
    if entry.done then
        if pending[id] == entry then pending[id] = nil end
        return { status = "done", isError = entry.result.isError, text = entry.result.text }
    end
    return { status = "pending", id = id }
end

---@param id string
---@return Coterie.Completed | Coterie.Pending | Coterie.PollError
function M.poll(id)
    if type(id) ~= "string" then return { status = "error", isError = true, text = "invalid request id" } end
    local entry = pending[id]
    if not entry then return { status = "error", isError = true, text = "request expired or not found" } end
    if not entry.done then return { status = "pending", id = id } end
    pending[id] = nil
    return { status = "done", isError = entry.result.isError, text = entry.result.text }
end

return M
