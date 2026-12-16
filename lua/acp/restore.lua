local M = {}

local restoring = false

function M.refresh_history()
    local ok, acp = pcall(require, "acp")
    if not ok or type(acp.all_sessions) ~= "function" then return end
    local sessions_ok, sessions = pcall(acp.all_sessions)
    if not sessions_ok or type(sessions) ~= "table" then return end
    for _, session in ipairs(sessions) do
        if type(session.record_history) == "function" then pcall(session.record_history) end
    end
end

local function entries_by_buffer()
    local history = require "acp.history"
    local entries = {}
    for _, entry in ipairs(history.list()) do
        local buffer = entry.buffer
        if type(buffer) == "string" and buffer ~= "" and not entries[buffer] then
            entries[buffer] = entry
        end
    end
    return entries
end

function M.restore()
    if restoring then return false end
    restoring = true
    local ok, err = pcall(function()
        local entries = entries_by_buffer()
        if next(entries) == nil then return end
        local registry = require "acp.registry"
        local current_buf = vim.api.nvim_get_current_buf()
        local focused_session
        for _, buf in ipairs(vim.api.nvim_list_bufs()) do
            if vim.api.nvim_buf_is_valid(buf) then
                local name = vim.api.nvim_buf_get_name(buf)
                local entry = vim.startswith(name, "acp://") and entries[name] or nil
                if entry then
                    local session = registry.restore_buffer(buf, entry)
                    if session and buf == current_buf then focused_session = session end
                end
            end
        end
        if focused_session then pcall(focused_session.focus, true) end
        local sidebar_ok, sidebar = pcall(require, "acp_sidebar")
        if sidebar_ok and type(sidebar) == "table" and type(sidebar.schedule_refresh) == "function" then
            pcall(sidebar.schedule_refresh)
        end
    end)
    restoring = false
    if not ok then
        vim.notify("ACP: could not restore sessions after restart: " .. tostring(err), vim.log.levels.WARN)
    end
    return ok
end

return M
