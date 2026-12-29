local M = {}

local restoring = false

function M.refresh_history()
    local ok, acp = pcall(require, "acp")
    if not ok or type(acp.all_sessions) ~= "function" then return end
    local sessions_ok, sessions = pcall(acp.all_sessions)
    if not sessions_ok or type(sessions) ~= "table" then return end
    local entries = {}
    for _, session in ipairs(sessions) do
        if type(session.history_entry) == "function" then
            local entry_ok, entry = pcall(session.history_entry)
            if entry_ok and entry then entries[#entries + 1] = entry end
        elseif type(session.record_history) == "function" then
            pcall(session.record_history)
        end
    end
    if #entries > 0 then require("acp.history").record_many(entries) end
end

local function entries_by_buffer()
    local history = require "acp.history"
    local entries = {}
    for _, entry in ipairs(history.list()) do
        local buffer = entry.buffer
        if type(buffer) == "string" and buffer ~= "" and not entries[buffer] then entries[buffer] = entry end
    end
    return entries
end

local function empty_placeholder(buf, name)
    name = name:gsub("^acp://agent/", "acp://")
    if not name:match "^acp://[%w%-]*%x%x%x%x%x%x%x%x%x%x%x%x$" then return false end
    if vim.b[buf].acp_session or vim.bo[buf].buftype ~= "" or vim.bo[buf].modified then return false end
    return not vim.api.nvim_buf_is_loaded(buf)
        or (vim.api.nvim_buf_line_count(buf) == 1 and vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == "")
end

function M.prepare_session_write()
    local cleared = {}
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if
            vim.api.nvim_buf_is_valid(buf)
            and vim.api.nvim_buf_get_name(buf) == "coterie://inbox"
            and vim.bo[buf].buftype == "acwrite"
            and not vim.bo[buf].modified
        then
            vim.bo[buf].buftype = ""
            cleared[#cleared + 1] = buf
        end
    end
    if #cleared > 0 then
        vim.schedule(function()
            for _, buf in ipairs(cleared) do
                if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].buftype == "" then
                    vim.bo[buf].buftype = "acwrite"
                end
            end
        end)
    end
end

function M.restore_inbox()
    local inbox
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if
            vim.api.nvim_buf_is_valid(buf)
            and vim.api.nvim_buf_get_name(buf) == "coterie://inbox"
            and (vim.api.nvim_buf_is_loaded(buf) or #vim.fn.win_findbuf(buf) > 0)
        then
            inbox = inbox or require "acp.inbox"
            inbox.read(buf)
        end
    end
end

function M.restore()
    if restoring then return false end
    restoring = true
    local ok, err = pcall(function()
        local entries = entries_by_buffer()
        local current_buf = vim.api.nvim_get_current_buf()
        local focused_session
        local registry
        for _, buf in ipairs(vim.api.nvim_list_bufs()) do
            if vim.api.nvim_buf_is_valid(buf) then
                local name = vim.api.nvim_buf_get_name(buf)
                local entry = vim.startswith(name, "acp://") and entries[name] or nil
                if entry then
                    registry = registry or require "acp.registry"
                    local session = registry.restore_buffer(buf, entry)
                    if session and buf == current_buf then focused_session = session end
                elseif empty_placeholder(buf, name) then
                    pcall(vim.api.nvim_buf_delete, buf, {})
                end
            end
        end
        M.restore_inbox()
        if focused_session then pcall(focused_session.focus, true) end
    end)
    restoring = false
    if not ok then
        vim.notify("ACP: could not restore sessions after restart: " .. tostring(err), vim.log.levels.WARN)
    end
    return ok
end

return M
