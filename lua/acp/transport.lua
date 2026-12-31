local M = {}

---@alias Coterie.ResponseHandler fun(err?: { code?: integer, message: string, data?: any }, result?: table)

---@param state Coterie.State
---@param controller Coterie.Session
---@return Coterie.Connection
function M.new_connection(state, controller)
    ---@class Coterie.Connection
    ---@field protocol_version 1|2
    ---@field prompt? table
    ---@field job? integer
    ---@field owner_state Coterie.State
    ---@field root_controller Coterie.Session
    ---@field pending table<integer, Coterie.ResponseHandler>
    ---@field stderr string[]
    ---@field questions? table<string, table>
    ---@field harness? string
    ---@field subagent_tool_call_id? Coterie.SubagentToolCallIdConfig
    ---@field guide_via_env? boolean
    local conn = {
        protocol_version = 1,
        owner_state = state,
        root_controller = controller,
        next_id = 0,
        pending = {},
        stderr = {},
        views = {},
        startup_messages = {},
    }
    return conn
end

-- A harness switch can address either process directly. Normal session
-- traffic goes through the connection shared by the root and its children.
---@param target Coterie.State|Coterie.Connection
---@return Coterie.Connection?
local function connection(target)
    if not target.owner_state then return target.connection end
    ---@cast target Coterie.Connection
    return target
end

---@param target Coterie.State|Coterie.Connection
---@return integer?
function M.job(target)
    local conn = connection(target)
    return conn and conn.job
end

---@param target Coterie.State|Coterie.Connection
---@param msg table
---@return boolean
function M.send_raw(target, msg)
    local job = M.job(target)
    if not job then return false end
    local ok, encoded = pcall(vim.json.encode, msg)
    if not ok then return false end
    local sent, count = pcall(vim.fn.chansend, job, encoded .. "\n")
    return sent and count > 0
end

---@param target Coterie.State|Coterie.Connection
---@param method string
---@param params table
---@param on_result? Coterie.ResponseHandler
---@return integer? request_id
function M.request(target, method, params, on_result)
    local conn = connection(target)
    if not conn then
        if on_result then vim.schedule(function() on_result { message = "No ACP connection" } end) end
        return nil
    end
    conn.next_id = conn.next_id + 1
    local id = conn.next_id
    if on_result then conn.pending[id] = on_result end
    local sent = M.send_raw(conn, { jsonrpc = "2.0", id = id, method = method, params = params })
    if not sent and on_result then
        vim.schedule(function()
            if conn.pending[id] ~= on_result then return end
            conn.pending[id] = nil
            on_result { message = "Could not send " .. method .. " to the ACP agent" }
        end)
    end
    return id
end

---@param conn Coterie.Connection
---@param id integer
function M.cancel_request(conn, id) conn.pending[id] = nil end

---@param state Coterie.State
---@param method string
---@param params table
function M.notify(state, method, params) M.send_raw(state, { jsonrpc = "2.0", method = method, params = params }) end

---@param on_line fun(line: string)
---@return fun(data: string[])
function M.make_reader(on_line)
    local chunks = {}
    return function(data)
        local n = #data
        if n == 0 or (n == 1 and data[1] == "") then return end
        local first = data[1] or ""
        if n == 1 then
            if first ~= "" then chunks[#chunks + 1] = first end
            return
        end
        if first ~= "" then chunks[#chunks + 1] = first end
        if #chunks > 0 then
            local line = #chunks == 1 and chunks[1] or table.concat(chunks)
            chunks = {}
            if line ~= "" then on_line(line) end
        end
        for i = 2, n - 1 do
            local line = data[i]
            if line ~= "" then on_line(line) end
        end
        local tail = data[n]
        if tail and tail ~= "" then chunks[1] = tail end
    end
end

return M
