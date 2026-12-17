local api = vim.api

local M = {}

local state = {
    buf = nil,
    win = nil,
    refresh_pending = false,
    line_map = {},
    collapsed = {},
    pinned = {},
    current_token = nil,
    last_render = 0,
}

local NS = api.nvim_create_namespace "acp_sidebar"

local function hl(name, spec) vim.api.nvim_set_hl(0, name, spec) end

hl("AcpSidebarHeader", { link = "Title", default = true })
hl("AcpSidebarProject", { link = "Directory", default = true })
hl("AcpSidebarWorking", { fg = 0x3fb950, default = true })
hl("AcpSidebarIdle", { link = "Comment", default = true })
hl("AcpSidebarFailed", { link = "ErrorMsg", default = true })
hl("AcpSidebarBackground", { link = "DiagnosticWarn", default = true })
hl("AcpSidebarSubagent", { link = "Comment", default = true })
hl("AcpSidebarCurrent", { link = "CursorLine", default = true })
hl("AcpSidebarKey", { link = "Special", default = true })

local function acp()
    local ok, mod = pcall(require, "acp")
    if ok then return mod end
end

local function is_open()
    return state.buf and api.nvim_buf_is_valid(state.buf) and state.win and api.nvim_win_is_valid(state.win)
end

local function sidebar_win()
    if is_open() then return state.win end
    for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
        if api.nvim_win_get_config(win).relative == "" then
            local buf = api.nvim_win_get_buf(win)
            if api.nvim_buf_is_valid(buf) and vim.bo[buf].filetype == "acp-sidebar" then
                state.buf, state.win = buf, win
                return win
            end
        end
    end
end

local function short_path(path)
    if type(path) ~= "string" or path == "" then return "" end
    local home = vim.env.HOME
    if home and home ~= "" and path:sub(1, #home) == home then path = "~" .. path:sub(#home + 1) end
    local parts = vim.split(path, "/", { plain = true })
    if #parts <= 3 then return path end
    return "…/" .. table.concat({ parts[#parts - 1], parts[#parts] }, "/")
end

local function project_name(root)
    if type(root) ~= "string" or root == "" then return "(no project)" end
    local base = vim.fs.basename(root)
    if base and base ~= "" then return base end
    return root
end

local function title_of(item)
    local title = item.title or item.name or ""
    title = tostring(title):gsub("%s+", " "):match "^%s*(.-)%s*$"
    if title == "" and item.session_id then title = tostring(item.session_id):sub(1, 12) end
    if title == "" then title = "(untitled)" end
    return title
end

local function descriptor_key(item) return tostring(item.token or item.session_id or item.buf or title_of(item)) end

local function is_current(item)
    if item.current then return true end
    local mod = acp()
    if mod and type(mod.current_session_token) == "function" then
        local token = mod.current_session_token()
        if token and token == item.token then return true end
    end
    local cur = api.nvim_get_current_buf()
    return item.buf ~= nil and item.buf == cur
end

local function insert_line(lines, marks, text, hl_group, data)
    lines[#lines + 1] = text
    if hl_group or data then
        marks[#marks + 1] = {
            row = #lines - 1,
            hl = hl_group,
            data = data,
        }
    end
end

local function render()
    if not is_open() then return end
    local buf, win = state.buf, state.win
    local mod = acp()
    local items = {}
    if mod and type(mod.sidebar_sessions) == "function" then
        local ok, result = pcall(mod.sidebar_sessions)
        if ok and type(result) == "table" then items = result end
    end
    local function current_key()
        for _, item in ipairs(items) do
            if is_current(item) then return descriptor_key(item) end
        end
    end
    state.current_token = current_key()

    local lines, marks = {}, {}
    local line_map = {}
    local working = 0
    for _, item in ipairs(items) do
        if item.working then working = working + 1 end
    end
    local title = " ACP"
    if #items > 0 then title = (" ACP · %d / %d working"):format(working, #items) end
    lines[#lines + 1] = title
    marks[#marks + 1] = { row = 0, hl = "AcpSidebarHeader" }
    lines[#lines + 1] = string.rep("─", math.max(1, vim.api.nvim_win_get_width(win)))
    marks[#marks + 1] = { row = 1, hl = "AcpSidebarHeader" }

    local projects = {}
    local order = {}
    for _, item in ipairs(items) do
        local root = item.root or item.cwd or ""
        if not projects[root] then
            projects[root] = {}
            order[#order + 1] = root
        end
        projects[root][#projects[root] + 1] = item
    end
    table.sort(order, function(a, b)
        local aw, bw = false, false
        for _, item in ipairs(projects[a]) do
            if item.working then aw = true end
        end
        for _, item in ipairs(projects[b]) do
            if item.working then bw = true end
        end
        if aw ~= bw then return aw end
        return a < b
    end)

    if #order == 0 then
        lines[#lines + 1] = ""
        lines[#lines + 1] = " No threads"
        marks[#marks + 1] = { row = #lines - 1, hl = "AcpSidebarIdle" }
        lines[#lines + 1] = " n  new thread"
        marks[#marks + 1] = { row = #lines - 1, hl = "AcpSidebarKey" }
    end

    for _, root in ipairs(order) do
        local list = projects[root]
        local collapsed = state.collapsed[root] == true
        local arrow = collapsed and "▸" or "▾"
        local label = ("%s %s"):format(arrow, project_name(root))
        local busy = false
        for _, item in ipairs(list) do
            if item.working then busy = true end
        end
        lines[#lines + 1] = ""
        lines[#lines + 1] = label
        marks[#marks + 1] = {
            row = #lines - 1,
            hl = busy and "AcpSidebarWorking" or "AcpSidebarProject",
            data = { type = "project", root = root },
        }
        line_map[#lines] = { type = "project", root = root }
        if not collapsed then
            -- Render roots before their children; orphan children fall back to root order.
            local emitted = {}
            local function emit(item, depth)
                if emitted[item] or not item then return end
                emitted[item] = true
                local key = descriptor_key(item)
                local current = key == state.current_token
                local prefix = depth > 0 and string.rep("  ", depth) .. "↳ " or "  "
                local timer = item.started_at and item.working and item.started_at or nil
                local icon = "○"
                local icon_hl = "AcpSidebarIdle"
                local status_text = ""
                if item.failed or item.status == "error" or item.status == "dead" then
                    icon = "✕"
                    icon_hl = "AcpSidebarFailed"
                    status_text = " failed"
                elseif item.working then
                    icon = "●"
                    icon_hl = "AcpSidebarWorking"
                    status_text = item.phase and (" " .. tostring(item.phase)) or " working"
                elseif (item.background or 0) > 0 then
                    icon = "◐"
                    icon_hl = "AcpSidebarBackground"
                    status_text = (" %d bg"):format(item.background)
                elseif item.requires_action then
                    icon = "!"
                    icon_hl = "AcpSidebarBackground"
                    status_text = " action"
                elseif item.status == "starting" or item.status == "loading" then
                    icon = "◌"
                    icon_hl = "AcpSidebarWorking"
                    status_text = " " .. item.status
                end
                local suffix = ""
                if item.pinned or state.pinned[key] then suffix = suffix .. " *" end
                if item.depth and item.depth > 0 then suffix = suffix .. (" [subagent]"):format() end
                local text = prefix .. icon .. " " .. title_of(item) .. status_text .. suffix
                local width = vim.api.nvim_win_get_width(win) - 1
                if vim.api.nvim_strwidth(text) > width then
                    local cut = vim.fn.strcharpart(text, 0, math.max(1, width - 1))
                    text = cut .. "…"
                end
                lines[#lines + 1] = text
                marks[#marks + 1] = {
                    row = #lines - 1,
                    hl = icon_hl,
                    data = { type = "thread", item = item, key = key },
                }
                line_map[#lines] = { type = "thread", item = item, key = key }
                if current then
                    marks[#marks + 1] = {
                        row = #lines - 1,
                        hl = "AcpSidebarCurrent",
                        line_hl = true,
                    }
                end
                for _, sub in ipairs(item.subagents or {}) do
                    if sub.active then
                        local agent = type(sub.agent) == "string" and sub.agent ~= "" and sub.agent or "subagent"
                        local detail = type(sub.description) == "string" and sub.description or ""
                        detail = detail:gsub("%s+", " "):match "^%s*(.-)%s*$" or ""
                        local status = tostring(sub.status or "pending")
                        local icon = status == "pending" and "◌" or "●"
                        local sub_body = string.rep("  ", depth + 1) .. "↳ " .. icon .. " " .. agent
                        if detail ~= "" then sub_body = sub_body .. ": " .. detail end
                        local sub_suffix = " " .. status
                        local sub_width = vim.api.nvim_win_get_width(win) - 1
                        local body_width = sub_width - vim.api.nvim_strwidth(sub_suffix)
                        if vim.api.nvim_strwidth(sub_body) > body_width and body_width > 0 then
                            sub_body = vim.fn.strcharpart(sub_body, 0, math.max(1, body_width - 1)) .. "…"
                        end
                        local sub_text = sub_body .. sub_suffix
                        lines[#lines + 1] = sub_text
                        marks[#marks + 1] = {
                            row = #lines - 1,
                            hl = "AcpSidebarWorking",
                            data = { type = "subagent", item = item, key = key, subagent = sub },
                        }
                        line_map[#lines] = { type = "subagent", item = item, key = key, subagent = sub }
                    end
                end
                if depth == 0 then
                    for _, child in ipairs(list) do
                        if child.parent_key == key or (child.parent_token and child.parent_token == item.token) then
                            emit(child, depth + 1)
                        end
                    end
                end
            end
            for _, item in ipairs(list) do
                if not item.parent_key and not item.parent_token then emit(item, 0) end
            end
            for _, item in ipairs(list) do
                if not emitted[item] then emit(item, item.depth or 1) end
            end
        end
    end

    lines[#lines + 1] = ""
    lines[#lines + 1] = " n new  r refresh  q close"
    marks[#marks + 1] = { row = #lines - 1, hl = "AcpSidebarIdle" }

    state.line_map = line_map
    vim.bo[buf].modifiable = true
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    api.nvim_buf_clear_namespace(buf, NS, 0, -1)
    for _, mark in ipairs(marks) do
        if mark.line_hl then
            api.nvim_buf_set_extmark(buf, NS, mark.row, 0, {
                end_row = mark.row + 1,
                end_col = 0,
                hl_group = mark.hl,
                priority = 100,
            })
        elseif mark.hl then
            local line = lines[mark.row + 1] or ""
            local col = line:find("[^%s]", 1) or 1
            api.nvim_buf_set_extmark(buf, NS, mark.row, col - 1, {
                end_row = mark.row,
                end_col = #line,
                hl_group = mark.hl,
                priority = 100,
            })
        end
    end
    state.last_render = vim.uv.now()
end

function M.schedule_refresh()
    if state.refresh_pending then return end
    state.refresh_pending = true
    vim.defer_fn(function()
        state.refresh_pending = false
        if is_open() then render() end
    end, 40)
end

local function selected_entry()
    if not is_open() then return nil end
    local row = api.nvim_win_get_cursor(state.win)[1]
    return state.line_map[row]
end

local function focus_sidebar()
    local win = sidebar_win()
    if win then api.nvim_set_current_win(win) end
end

function M.refresh()
    if is_open() then render() end
end

local function open_thread(item)
    local mod = acp()
    if not mod or not item then return end
    if type(mod.focus_session) == "function" then mod.focus_session(item.token or item.session_id) end
end

local function new_thread(root)
    local mod = acp()
    if not mod then return end
    if type(mod.new_thread) == "function" then
        mod.new_thread { cwd = root }
    elseif type(mod.open) == "function" then
        mod.open { cwd = root, focus = true }
    end
end

local function toggle_project(entry)
    if not entry or entry.type ~= "project" then return end
    state.collapsed[entry.root] = not state.collapsed[entry.root]
    render()
end

local function setup_buffer(buf)
    local opts = { buffer = buf, nowait = true, silent = true }
    vim.bo[buf].filetype = "acp-sidebar"
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].swapfile = false
    vim.bo[buf].modifiable = false
    vim.api.nvim_buf_set_name(buf, "acp-sidebar://" .. buf)
    vim.keymap.set("n", "<CR>", function()
        local entry = selected_entry()
        if not entry then return end
        if entry.type == "project" then
            toggle_project(entry)
        else
            open_thread(entry.item)
            focus_sidebar()
        end
    end, opts)
    vim.keymap.set("n", "o", function()
        local entry = selected_entry()
        if not entry then return end
        if entry.type == "project" then
            toggle_project(entry)
        else
            open_thread(entry.item)
        end
    end, opts)
    vim.keymap.set("n", "n", function()
        local entry = selected_entry()
        local root
        if entry then
            if entry.type == "project" then
                root = entry.root
            else
                root = entry.item.root or entry.item.cwd
            end
        end
        new_thread(root)
    end, opts)
    vim.keymap.set("n", "a", function()
        local entry = selected_entry()
        local root = entry and (entry.type == "project" and entry.root or (entry.item.root or entry.item.cwd))
        new_thread(root)
    end, opts)
    vim.keymap.set("n", "r", function() render() end, opts)
    vim.keymap.set("n", "q", function() M.close() end, opts)
    vim.keymap.set("n", "<Esc>", function() M.close() end, opts)
    vim.keymap.set("n", "<Tab>", function()
        local win = sidebar_win()
        if win then api.nvim_set_current_win(win) end
        local row = api.nvim_win_get_cursor(state.win)[1]
        local step = vim.v.count1 or 1
        local next_row
        for i = row + step, #state.line_map, row < i and 1 or 1 do
            local entry = state.line_map[i]
            if entry and entry.type == "thread" then
                next_row = i
                break
            end
        end
        if next_row then api.nvim_win_set_cursor(state.win, { next_row, 0 }) end
    end, opts)
    vim.keymap.set("n", "<LeftMouse>", function()
        local mouse = vim.fn.getmousepos()
        local win = sidebar_win()
        if not win or mouse.winid ~= win then return end
        local entry = state.line_map[mouse.line]
        if not entry then return end
        api.nvim_set_current_win(win)
        api.nvim_win_set_cursor(win, { mouse.line, 0 })
        if entry.type == "project" then
            toggle_project(entry)
        else
            open_thread(entry.item)
        end
    end, opts)
    vim.api.nvim_create_autocmd({ "WinClosed" }, {
        buffer = buf,
        callback = function(ev)
            if tonumber(ev.match) == state.win then state.win = nil end
        end,
    })
end

function M.open(opts)
    opts = opts or {}
    local existing = sidebar_win()
    if existing then
        if not opts.silent then api.nvim_set_current_win(existing) end
        render()
        return existing
    end
    local buf = state.buf
    if not buf or not api.nvim_buf_is_valid(buf) then
        buf = api.nvim_create_buf(false, true)
        setup_buffer(buf)
        state.buf = buf
    end
    local anchor
    local cur_win = api.nvim_get_current_win()
    if api.nvim_win_get_config(cur_win).relative == "" then anchor = cur_win end
    if not anchor then anchor = api.nvim_tabpage_get_win(0) end
    local ok, win = pcall(api.nvim_open_win, buf, false, { split = "left", win = anchor })
    if not ok or not win then
        vim.cmd "topleft vertical split"
        win = api.nvim_get_current_win()
        api.nvim_win_set_buf(win, buf)
    end
    state.win = win
    local function setopt(name, value) api.nvim_set_option_value(name, value, { scope = "local", win = win }) end
    setopt("number", false)
    setopt("relativenumber", false)
    setopt("signcolumn", "no")
    setopt("cursorline", true)
    setopt("wrap", false)
    setopt("list", false)
    setopt("winfixwidth", true)
    api.nvim_win_set_width(win, math.max(24, math.min(40, opts.width or 32)))
    if not opts.silent then api.nvim_set_current_win(win) end
    render()
    return win
end

function M.close()
    local win = sidebar_win()
    if win then pcall(api.nvim_win_close, win, true) end
    state.win = nil
end

function M.toggle()
    if sidebar_win() then
        M.close()
    else
        M.open { silent = false }
        focus_sidebar()
    end
end

function M.is_open() return sidebar_win() ~= nil end

api.nvim_create_autocmd("BufEnter", {
    group = api.nvim_create_augroup("acp_sidebar", { clear = true }),
    callback = function(ev)
        if not is_open() then return end
        if api.nvim_get_current_win() == state.win then return end
        if api.nvim_get_current_buf() == state.buf then return end
        state.refresh_pending = false
        render()
    end,
})

return M
