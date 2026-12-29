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

local function split_target()
    local tab = api.nvim_get_current_tabpage()
    local count, right, col = 0, nil, -1
    for _, win in ipairs(api.nvim_tabpage_list_wins(tab)) do
        if view.normal_window(win) and vim.b[api.nvim_win_get_buf(win)].acp_session then
            count = count + 1
            if count >= MAX_WINDOWS then return end
            local x = api.nvim_win_get_position(win)[2]
            if x > col then
                right, col = win, x
            end
        end
    end
    return right or view.fallback_main_window()
end

function M.status(info)
    if info.questions.pending > 0 or info.requires_action then return "question" end
    if info.failed or info.subagent_state == "failed" or info.stop_reason == "error" then return "failed" end
    if info.working then return "working" end
    if info.read_only then
        if info.stop_reason == "end_turn" or info.subagent_state == "completed" then return "done" end
        return info.stop_reason or info.subagent_state or "unknown"
    end
    return "idle"
end

function M.display_name(name)
    name = vim.trim((name:gsub("%s+", " ")))
    if vim.fn.strchars(name) > 40 then return vim.fn.strcharpart(name, 0, 37) .. "..." end
    return name
end

function M.buffer_name(state)
    if state.child_uri then return state.child_uri end
    if state.buf and api.nvim_buf_is_valid(state.buf) then return api.nvim_buf_get_name(state.buf) end
end

---@class Coterie.WorkerLink
---@field uri string
---@field name? string
---@field harness? string
---@field model? string
---@field effort? string
---@field toolCallId? string
---@field prompt? integer

local function launch_command(block)
    local raw = block.rawInput
    local command = type(raw) == "table" and (raw.command or raw.cmd) or raw
    if type(command) == "table" and vim.islist(command) then
        command = table.concat(vim.tbl_map(tostring, command), " ")
    end
    if type(command) ~= "string" then command = block.title end
    if type(command) ~= "string" or not command:find("launch_agent_ui", 1, true) then return end
    command = command:gsub("\\(['\"])", "%1")
    if
        command == "launch_agent_ui"
        or command:find("%f[%w_]launch_agent_ui%s*[({]")
        or command:find("['\"]launch_agent_ui['\"]%s*,")
    then
        return command
    end
end

local function contains_uri(value, pattern)
    if type(value) == "string" then return value:find(pattern) ~= nil end
    if type(value) == "table" then
        for _, part in pairs(value) do
            if contains_uri(part, pattern) then return true end
        end
    end
    return false
end

local function worker_tool(launches, link)
    local returned, named
    local uri = vim.pesc(link.uri) .. "%f[^%w_.%-]"
    local name = type(link.name) == "string" and "%f[%w_]name%s*=%s*['\"]" .. vim.pesc(link.name) .. "['\"]"
    for _, launch in ipairs(launches) do
        local block = launch.block
        if contains_uri(block.rawOutput, uri) or contains_uri(block.content, uri) then
            if returned then return end
            returned = launch
        end
        if name and (not link.prompt or link.prompt == launch.prompt) and launch.command:find(name) then
            if named == nil then
                named = launch
            else
                named = false
            end
        end
    end
    return returned or named
end

---@return Coterie.WorkerLink[]
function M.worker_links(blocks)
    local links = {}
    for _, block in ipairs(blocks) do
        if block.worker_link then links[#links + 1] = block.worker_link end
    end
    return links
end

---@param links Coterie.WorkerLink[]
---@param live? boolean
function M.restore_worker_links(blocks, links, system_notification, live)
    if #links == 0 then return blocks end
    local tools, prompts, system_by_text, launches = {}, {}, {}, {}
    for i, block in ipairs(blocks) do
        if block.kind == "tool" and block.id and not block.scope then
            tools[block.id] = i
            local command = launch_command(block)
            if command then
                launches[#launches + 1] = { block = block, index = i, prompt = #prompts, command = command }
            end
        elseif block.kind == "user" and not system_notification(block) then
            prompts[#prompts + 1] = i
        elseif block.kind == "system" and block.text then
            system_by_text[block.text] = block
        end
    end
    local after, moved = {}, {}
    for _, link in ipairs(links) do
        local uri = type(link) == "table" and link.uri
        if type(uri) == "string" and uri:match "^acp://%S+$" then
            local existing = system_by_text[uri]
            if live and not existing then link.prompt = #prompts end
            local launch = worker_tool(launches, link)
            if launch then link.toolCallId, link.prompt = launch.block.id, launch.prompt end
            local block = existing or { kind = "system", text = uri }
            block.worker_link = link
            system_by_text[uri] = block
            if not moved[block] and (launch or not existing) then
                local index = launch and launch.index
                    or tools[link.toolCallId]
                    or (not live and prompts[link.prompt])
                    or #blocks
                after[index] = after[index] or {}
                table.insert(after[index], block)
                moved[block] = true
            end
        end
    end
    local result = after[0] or {}
    for i, block in ipairs(blocks) do
        if not moved[block] then result[#result + 1] = block end
        if after[i] then vim.list_extend(result, after[i]) end
    end
    return result
end

function M.subagent_info(update)
    if update.sessionUpdate == "subagent_update" then return update end
    local snapshot = update.state
    if update.sessionUpdate == "subagent_spawned" then snapshot = "running" end
    if type(snapshot) == "string" then snapshot = { state = snapshot } end
    return {
        sessionId = update.subagentSessionId,
        title = update.name,
        description = update.task,
        capabilities = update.capabilities,
        state = snapshot,
    }
end

function M.add_child_block(state, child_id, update)
    local transcript = state.transcript
    local path = state.connection and state.connection.subagent_tool_id_path
    local id = update.toolCallId or (path and vim.tbl_get(update, unpack(path)))
    local block = { kind = "subagent", session_id = child_id }
    if type(id) == "string" and id ~= "" then
        local tool = transcript.tools[id]
        if tool and not tool.session_id then
            tool.session_id = child_id
            return
        end
        if not tool then transcript.tools[id] = block end
    end
    table.insert(transcript.blocks, block)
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
    elseif block.kind == "tool" then
        id = block.session_id
        if type(block.content) == "table" then
            for _, item in ipairs(block.content) do
                if type(item) == "table" and item.type == "session" and item.sessionId ~= state.session_id then
                    if id and id ~= item.sessionId then return end
                    id = item.sessionId
                end
            end
        end
        if not id and type(block.rawOutput) == "table" then
            local metadata = type(block.rawOutput.metadata) == "table" and block.rawOutput.metadata or {}
            local child_id = metadata.sessionID or metadata.sessionId or metadata.session_id
            if type(child_id) == "string" and child_id ~= "" and child_id ~= state.session_id then id = child_id end
        end
    end
    local peer = state.connection.views[id]
    if peer and M.buffer_name(peer.state) then return peer.state, direction end
end

-- Group only direct child traffic. Leave the actual transcript intact for replay and RPC.
function M.group_children(state, blocks)
    if not next(state.children) then return blocks end
    local rows, result = {}, {}
    for _, block in ipairs(blocks) do
        local id, direction
        if block.kind == "subagent" then
            id = block.session_id
        elseif block.kind == "session_message" then
            local peer, side = M.linked_session(state, block)
            if peer then
                id, direction = peer.session_id, side
            end
        end
        local child = state.children[id]
        if not child then
            result[#result + 1] = block
        else
            local row = rows[id]
            if not row then
                local info = child.agent_info()
                row = {
                    kind = "subagent",
                    session_id = id,
                    uri = info.child_uri,
                    name = info.name or info.title,
                    description = info.description,
                    status = M.status(info),
                    error = info.error,
                    messages = {},
                }
                rows[id] = row
                result[#result + 1] = row
            end
            if direction and block.text and block.text:find "%S" then
                row.messages[#row.messages + 1] = { direction = direction, text = block.text }
                if direction == "to" then row.task = block.text end
                if direction == "from" then row.reply = block.text end
            end
        end
    end
    for id, row in pairs(rows) do
        if row.status == "done" or row.status == "idle" then
            row.result = state.children[id].last_agent_text() or row.reply
        end
    end
    return result
end

local function custom_inbox_title(info)
    local ok, inbox = pcall(require, "acp.inbox")
    if not ok or type(inbox) ~= "table" or type(inbox.custom_title) ~= "function" then return nil end
    return inbox.custom_title {
        id = info.token,
        harness = info.harness,
        session_id = info.session_id,
    }
end

local function entries(sessions, include_idle)
    local out = {}
    for _, session in ipairs(sessions) do
        local info = session.agent_info()
        local buffered = info.buf and api.nvim_buf_is_valid(info.buf)
        local status = M.status(info)
        local active = info.child_uri and (include_idle or info.working or status == "question" or status == "failed")
        if (buffered or active) and (info.status ~= "dead" or info.exit_failed) then
            local raw_name = custom_inbox_title(info)
                or info.name
                or info.title
                or info.session_title
                or info.first_prompt
                or info.harness
                or "agent"
            local name = M.display_name(raw_name)
            local address = tostring(info.buf or info.token)
            local word = not info.read_only and not info.failed and info.name or nil
            if not word or word:find "%s" or word:match "^%d+$" then word = address end
            out[#out + 1] = {
                session = session,
                info = info,
                address = address,
                word = word,
                name = name,
                harness = info.harness or "",
                status = status,
            }
        end
    end
    return out
end

function M.complete(sessions, lead)
    local matches = {}
    for _, item in ipairs(entries(sessions)) do
        local abbr = item.word == item.address and (item.address .. "  " .. item.name)
            or (item.name ~= item.word and (item.word .. "  " .. item.name) or item.name)
        matches[#matches + 1] = {
            word = item.word,
            abbr = abbr,
            menu = item.harness .. "  " .. item.status,
            info = table.concat({ item.address, item.word, item.name, item.harness, item.status }, " "),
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
        lines[#lines + 1] = ("%3s  %s%s  %-10s  %s"):format(item.address, item.name, pad, item.harness, item.status)
    end
    api.nvim_echo({ { #lines == 0 and "No agents running" or table.concat(lines, "\n") } }, false, {})
end

function M.switch(sessions, name)
    local target, workers = nil, {}
    for _, item in ipairs(entries(sessions)) do
        local info = item.info
        if item.address == name or (not name:match "^%d+$" and not info.read_only and info.name == name) then
            target = item
        end
        if info.buf and (info.name or info.parent_address or info.read_only) then workers[info.buf] = true end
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
            if x > col then
                worker, col = win, x
            end
        end
    end
    if worker then
        api.nvim_set_current_win(worker)
        if buf then
            vim.cmd.buffer(tostring(buf))
        else
            vim.cmd.edit(target.info.child_uri)
        end
    else
        local anchor = split_target()
        if not anchor or not target.session.open_split { win = anchor, focus = true } then
            local command = buf and (":buffer " .. buf) or (":edit " .. target.info.child_uri)
            vim.notify("ACP: no free agent window. Use " .. command, vim.log.levels.WARN)
            return
        end
    end
    target.session.focus_question()
end

-- Resolve the parent once per state change.
function M.refresh(sessions)
    local items = entries(sessions, true)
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
                local label = api.nvim_strwidth(item.name) <= 20 and item.name or item.word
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
