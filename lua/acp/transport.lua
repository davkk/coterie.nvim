local M = {}

function M.job(state)
    local conn = state.connection
    if conn then return conn.job end
    return state.job
end

function M.send_raw(state, msg)
    local job = M.job(state)
    if not job then return false end
    local ok, encoded = pcall(vim.json.encode, msg)
    if not ok then return false end
    local sent, count = pcall(vim.fn.chansend, job, encoded .. "\n")
    return sent and count > 0
end

function M.request(state, method, params, on_result)
    local target = state.connection or state
    target.next_id = (target.next_id or 0) + 1
    local id = target.next_id
    if on_result then
        target.pending = target.pending or {}
        target.pending[id] = on_result
    end
    local sent = M.send_raw(state, { jsonrpc = "2.0", id = id, method = method, params = params })
    if not sent and on_result then
        vim.schedule(function()
            if target.pending[id] ~= on_result then return end
            target.pending[id] = nil
            on_result({ message = "Could not send " .. method .. " to the ACP agent" })
        end)
    end
    return id
end

function M.cancel_request(state, id)
    local target = state.connection or state
    if target.pending then target.pending[id] = nil end
end

function M.notify(state, method, params)
    M.send_raw(state, { jsonrpc = "2.0", method = method, params = params })
end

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
