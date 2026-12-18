local api = vim.api
local view = require "acp.view"
local M = {}

local MAX_WINDOWS = 3
local seen_failures = setmetatable({}, { __mode = "k" })

local function visible_window(buf)
    if not buf then return end
    local other
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        if view.normal_window(win) then
            if api.nvim_win_get_tabpage(win) == api.nvim_get_current_tabpage() then return win end
            other = other or win
        end
    end
    return other
end

-- Count windows, including the main conversation and any manual splits.
-- A hidden caller has no layout to extend.
function M.split_target(caller)
    local anchor = caller and visible_window(caller.buf)
    if caller and not anchor then return end
    local tab = anchor and api.nvim_win_get_tabpage(anchor) or api.nvim_get_current_tabpage()
    local count, right, col = 0, nil, -1
    for _, win in ipairs(api.nvim_tabpage_list_wins(tab)) do
        if view.normal_window(win) and vim.b[api.nvim_win_get_buf(win)].acp_session then
            count = count + 1
            if count >= MAX_WINDOWS then return end
            local x = api.nvim_win_get_position(win)[2]
            if x > col then right, col = win, x end
        end
    end
    return right or view.fallback_main_window()
end

local function status(info)
    if info.questions.pending > 0 or info.requires_action then return "question" end
    if info.failed or info.subagent_state == "failed" then return "failed" end
    if info.working then return "working" end
    if info.read_only then return info.subagent_state or "idle" end
    return "idle"
end

function M.display_name(name)
    name = vim.trim((name:gsub("%s+", " ")))
    if vim.fn.strchars(name) > 40 then return vim.fn.strcharpart(name, 0, 37) .. "..." end
    return name
end

function M.linked_session(state, block)
    if not block or not state.connection then return end
    local id, direction
    if block.kind == "session_message" then
        if type(block.sender) == "string" and block.sender ~= state.session_id then
            id, direction = block.sender, "from"
        end
        if type(block.recipient) == "string" and block.recipient ~= state.session_id then
            if id then return end
            id, direction = block.recipient, "to"
        end
    elseif block.kind == "tool" and type(block.content) == "table" then
        for _, item in ipairs(block.content) do
            if type(item) == "table" and item.type == "session" and item.sessionId ~= state.session_id then
                if id and id ~= item.sessionId then return end
                id = item.sessionId
            end
        end
    end
    local peer = state.connection.views[id]
    if peer and peer.state.buf and api.nvim_buf_is_valid(peer.state.buf) then return peer.state, direction end
end

local function entries(sessions)
    local out = {}
    for _, session in ipairs(sessions) do
        local info = session.agent_info()
        if info.buf and api.nvim_buf_is_valid(info.buf) and (info.status ~= "dead" or info.exit_failed) then
            local name = M.display_name(info.name or info.title or info.harness or "agent")
            local number = tostring(info.buf)
            local word = not info.read_only and not info.failed and info.name or nil
            if not word or word:find("%s") or word:match("^%d+$") then word = number end
            out[#out + 1] = {
                session = session,
                info = info,
                word = word,
                name = name,
                harness = info.harness or "",
                status = status(info),
            }
        end
    end
    return out
end

function M.complete(sessions, lead)
    local matches = {}
    for _, item in ipairs(entries(sessions)) do
        local number = tostring(item.info.buf)
        matches[#matches + 1] = {
            word = item.word,
            abbr = item.word == number and (number .. "  " .. item.name) or item.name,
            menu = item.harness .. "  " .. item.status,
            info = table.concat({ number, item.name, item.harness, item.status }, " "),
        }
    end
    if lead and lead ~= "" then return vim.fn.matchfuzzy(matches, lead, { key = "info" }) end
    return matches
end

function M.list(sessions)
    local items = entries(sessions)
    local lines, width = {}, 0
    for _, item in ipairs(items) do
        width = math.max(width, api.nvim_strwidth(item.name))
    end
    for _, item in ipairs(items) do
        local pad = string.rep(" ", width - api.nvim_strwidth(item.name))
        lines[#lines + 1] = ("%3d  %s%s  %-10s  %s"):format(item.info.buf, item.name, pad, item.harness, item.status)
    end
    api.nvim_echo({ { #lines == 0 and "No agents running" or table.concat(lines, "\n") } }, false, {})
end

function M.switch(sessions, name)
    local target, workers = nil, {}
    for _, item in ipairs(entries(sessions)) do
        local info = item.info
        if tostring(info.buf) == name or (not name:match("^%d+$") and not info.read_only and info.name == name) then
            target = item
        end
        if info.name or info.parent_address or info.read_only then workers[info.buf] = true end
    end
    if not target then
        vim.notify("ACP: no agent named " .. name, vim.log.levels.WARN)
        return
    end
    local buf = target.info.buf
    local visible = visible_window(buf)
    if visible then
        api.nvim_set_current_win(visible)
        target.session.focus_question()
        return
    end

    local worker, col = nil, -1
    for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
        if view.normal_window(win) and workers[api.nvim_win_get_buf(win)] and not vim.wo[win].winfixbuf then
            local x = api.nvim_win_get_position(win)[2]
            if win == api.nvim_get_current_win() then
                worker = win
                break
            end
            if x > col then worker, col = win, x end
        end
    end
    if worker then
        api.nvim_set_current_win(worker)
        vim.cmd.buffer(tostring(buf))
    else
        local anchor = M.split_target()
        if not anchor or not target.session.open_split { win = anchor, focus = true } then
            vim.notify("ACP: no free agent window. Use :buffer " .. buf, vim.log.levels.WARN)
            return
        end
    end
    target.session.focus_question()
end

-- Resolve the parent once per state change, outside the winbar animation.
function M.refresh(sessions)
    local items = entries(sessions)
    local by_address = {}
    for _, item in ipairs(items) do
        local info = item.info
        by_address[info.token] = item
        if info.session_id then by_address[info.session_id] = item end
        if info.name and not info.read_only then by_address[info.name] = item end
        item.count = 0
    end
    for _, item in ipairs(items) do
        local info = item.info
        local asks = item.status == "question"
        local failed = item.status == "failed"
        local hidden = (asks or failed) and not visible_window(info.buf)
        if not failed then
            seen_failures[item.session] = nil
        elseif not hidden or info.replayed then
            seen_failures[item.session] = true
        end
        local seen = { [item] = true }
        local parent = by_address[info.parent_token] or by_address[info.parent_address]
        while parent and not seen[parent] do
            seen[parent] = true
            if not failed and (not info.read_only or info.working or asks) then parent.count = parent.count + 1 end
            if hidden and (asks or (not parent.alert and not seen_failures[item.session])) then
                local label = api.nvim_strwidth(item.name) <= 20 and item.name or ("buffer " .. info.buf)
                parent.alert = label .. (asks and " asks" or " failed")
            end
            parent = by_address[parent.info.parent_token] or by_address[parent.info.parent_address]
        end
    end
    for _, item in ipairs(items) do
        item.session.set_agent_summary(item.count, item.alert)
    end
end

return M
