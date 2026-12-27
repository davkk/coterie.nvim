-- Threads as an ordinary buffer: edit the text, `:w` applies it.
local history = require "acp.history"
local registry = require "acp.registry"
local agents = require "acp.agents"

local api = vim.api
local M = {}

M.name = "coterie://inbox"

local SECTIONS = { "needs you", "ready", "working", "snoozed", "settled" }
local STALE = 7 * 24 * 3600
local UNITS = { m = 60, h = 3600, d = 24 * 3600 }

-- Line numbers stay with a thread while Neovim runs, so `u` can bring lines back.
local numbers, by_number = {}, {}
local shown = {}

local function path() return vim.g.acp_inbox_file or vim.fs.joinpath(vim.fn.stdpath "state", "coterie-inbox.json") end

local function load()
    local file = io.open(path(), "r")
    if not file then return {} end
    local ok, marks = pcall(vim.json.decode, file:read "*a")
    file:close()
    return ok and type(marks) == "table" and marks or {}
end

local function save(marks)
    vim.fn.mkdir(vim.fs.dirname(path()), "p")
    history.write_file(path() .. ".tmp-XXXXXX", vim.json.encode(marks), path())
end

--- A new message brings a settled or snoozed thread back.
function M.wake(session_id)
    if not session_id then return end
    local marks = load()
    local mark = marks[session_id]
    if not mark or mark.state == "active" then return end
    marks[session_id] = { state = "active" }
    save(marks)
end

local function words(text) return text and vim.trim((text:gsub("%s+", " "))) or "" end

local function thread(source)
    local title = words(source.title)
    if vim.fn.strchars(title) > 60 then title = vim.fn.strcharpart(title, 0, 57) .. "..." end
    return {
        name = words(source.name) ~= "" and words(source.name) or "chat",
        harness = words(source.harness or "agent"),
        title = title ~= "" and title or "(untitled)",
    }
end

local function threads()
    local out, by_key, replaced = {}, {}, {}
    local records = history.list()
    for _, record in ipairs(records) do
        for _, segment in ipairs(record.conversation and record.conversation.segments or {}) do
            if segment.sessionId ~= record.sessionId then replaced[segment.sessionId or ""] = true end
        end
    end
    for _, record in ipairs(records) do
        if not by_key[record.sessionId] and not replaced[record.sessionId] then
            local item = thread(record)
            item.key, item.id, item.record = record.sessionId, record.sessionId, record
            item.updated = record.updatedAt or 0
            by_key[item.key] = item
            out[#out + 1] = item
        end
    end
    for _, session in ipairs(registry.all_sessions()) do
        local info = session.info()
        local status = agents.status(info)
        local open = info.status ~= "dead" or info.exit_failed
        local blank = session.is_empty() and status == "idle"
        if open and not blank and not info.read_only then
            local key = info.session_id or ("token " .. info.token)
            local item = by_key[key]
            if not item then
                item = { key = key, updated = os.time() }
                by_key[key] = item
                out[#out + 1] = item
            end
            local record = item.record or {}
            for field, value in
                pairs(thread {
                    name = info.name or record.name,
                    harness = info.harness or record.harness,
                    title = info.title or record.title,
                })
            do
                item[field] = value
            end
            item.id, item.session, item.status = info.session_id, session, status
        end
    end
    table.sort(out, function(a, b)
        if a.updated ~= b.updated then return a.updated > b.updated end
        return a.key < b.key
    end)
    return out
end

local function classify(item, marks, now)
    local mark = marks[item.key]
    local failed = item.status == "failed"
    local function wake()
        mark = { state = "active" }
        marks[item.key] = mark
        return true
    end
    local changed = false
    if mark and mark.state ~= "active" then
        local expired = mark.state == "snoozed" and mark["until"] and mark["until"] <= now
        -- A question always surfaces; a failure only if it is news.
        if expired or item.status == "question" or (failed and not mark.failed) then changed = wake() end
    end
    local state = mark and mark.state
    if state == "settled" then return "settled", changed end
    if state == "snoozed" then return "snoozed", changed end
    if item.status == "question" or failed then return "needs you", changed end
    if item.status == "working" then return "working", changed end
    if not item.session and state ~= "active" and now - item.updated > STALE then return "settled", changed end
    return "ready", changed
end

local function pad(text, width) return text .. string.rep(" ", width - api.nvim_strwidth(text)) end

local function build()
    local marks, now, dirty = load(), os.time(), false
    local groups, name_width, harness_width = {}, 0, 0
    for _, section in ipairs(SECTIONS) do
        groups[section] = {}
    end
    shown = {}
    for _, item in ipairs(threads()) do
        local section, changed = classify(item, marks, now)
        dirty = dirty or changed
        if not numbers[item.key] then
            by_number[#by_number + 1] = item.key
            numbers[item.key] = #by_number
        end
        item.section = section
        item.suffix = section == "snoozed" and marks[item.key].label or nil
        shown[numbers[item.key]] = item
        groups[section][#groups[section] + 1] = item
        name_width = math.max(name_width, api.nvim_strwidth(item.name))
        harness_width = math.max(harness_width, api.nvim_strwidth(item.harness))
    end
    if dirty then save(marks) end
    local lines = {}
    for _, section in ipairs(SECTIONS) do
        lines[#lines + 1] = "# " .. section
        for _, item in ipairs(groups[section]) do
            local line = ("/%d %s  %s  %s"):format(
                numbers[item.key],
                pad(item.name, name_width),
                pad(item.harness, harness_width),
                item.title
            )
            lines[#lines + 1] = item.suffix and (line .. "  @" .. item.suffix) or line
        end
    end
    return lines
end

-- A refresh is not something to undo, unless it follows a `:w`.
local function render(buf, keep_undo)
    local lines = build()
    if vim.deep_equal(lines, api.nvim_buf_get_lines(buf, 0, -1, false)) then
        vim.bo[buf].modified = false
        return
    end
    local levels = vim.bo[buf].undolevels
    if keep_undo then
        -- one `u` then takes back the last edit, not just the redraw
        api.nvim_buf_call(buf, function() pcall(vim.cmd.undojoin) end)
    else
        vim.bo[buf].undolevels = -1
    end
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    if not keep_undo then vim.bo[buf].undolevels = levels end
    vim.bo[buf].modified = false
end

local function fold_settled(buf)
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        api.nvim_win_call(win, function()
            vim.wo[0][0].conceallevel = 3
            vim.wo[0][0].concealcursor = "nvic"
            vim.wo[0][0].foldmethod = "expr"
            vim.wo[0][0].foldexpr = "getline(v:lnum)=~#'^# '?'>1':'='"
            vim.wo[0][0].foldlevel = 1
            vim.wo[0][0].foldenable = true
            vim.cmd "silent! normal! zx"
            local header = vim.fn.search("^# settled$", "nw")
            if header > 0 and header < vim.fn.line "$" then vim.cmd(("silent! %dfoldclose"):format(header)) end
        end)
    end
end

local function parse_until(label, now)
    if label == "later" then return nil, true end
    if label == "tomorrow" then
        local day = os.date("*t", now + 24 * 3600) --[[@as osdate]]
        return os.time { year = day.year, month = day.month, day = day.day, hour = 9 }, true
    end
    local count, unit = label:match "^(%d+)([mhd])$"
    if count then return now + tonumber(count) * UNITS[unit], true end
    return nil, false
end

local function parse(lines)
    local seen, section, now = {}, "ready", os.time()
    for row, line in ipairs(lines) do
        local header = line:match "^# (.-)%s*$"
        if header and vim.list_contains(SECTIONS, header) then
            section = header
        elseif line:match "%S" then
            local number = tonumber(line:match "^/(%d+) ")
            local item = number and shown[number]
            if not item then return nil, ("line %d is not a thread"):format(row) end
            local suffix = line:match "%s@(%S+)%s*$"
            -- An "@name" that is part of the title is not a snooze.
            if suffix and suffix == item.title:match "%s@(%S+)$" then suffix = nil end
            local deadline
            if suffix and suffix ~= item.suffix then
                local ok
                deadline, ok = parse_until(suffix, now)
                if not ok then return nil, ("line %d: use @30m, @3h, @2d, @tomorrow or @later"):format(row) end
            end
            seen[number] = { section = section, suffix = suffix, deadline = deadline }
        end
    end
    return seen
end

local function write(buf)
    local seen, problem = parse(api.nvim_buf_get_lines(buf, 0, -1, false))
    if not seen then return vim.notify("Coterie: " .. problem, vim.log.levels.ERROR) end
    local marks = load()
    for number, item in pairs(shown) do
        local line, was = seen[number], item.section
        local mark
        local failed = item.status == "failed" or nil
        if not line or line.section == "settled" then
            if was ~= "settled" then mark = { state = "settled", failed = failed } end
        elseif was == "snoozed" and line.suffix == item.suffix then
            if line.section ~= "snoozed" then mark = { state = "active" } end
        elseif line.suffix then
            mark = { state = "snoozed", ["until"] = line.deadline, label = line.suffix, failed = failed }
        elseif line.section == "snoozed" and was ~= "snoozed" then
            mark = { state = "snoozed", label = "later", failed = failed }
        elseif was == "snoozed" or was == "settled" then
            mark = { state = "active" }
        end
        if mark then marks[item.key] = mark end
    end
    save(marks)
    render(buf, true)
    fold_settled(buf)
end

local function open()
    local item = shown[tonumber(api.nvim_get_current_line():match "^/(%d+) ") or 0]
    if not item then return end
    if item.session then
        local buf = item.session.info().buf
        if not buf or not api.nvim_buf_is_valid(buf) then return end
        local win = vim.fn.win_findbuf(buf)[1]
        if win then
            api.nvim_set_current_win(win)
        else
            vim.cmd.buffer(tostring(buf))
        end
        item.session.focus(true)
    else
        registry.resume(item.id, { harness = item.record.harness, focus = true })
    end
end

--- Fill a `coterie://inbox` buffer, for BufReadCmd.
function M.read(buf)
    vim.bo[buf].buftype = "acwrite"
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].swapfile = false
    vim.bo[buf].filetype = "coterie-inbox"
    vim.bo[buf].syntax = "coterie-inbox"
    render(buf, false)
    api.nvim_buf_call(buf, function()
        vim.cmd [[syntax clear]]
        vim.cmd [[syntax match CoterieInboxId "^/\d\+ " conceal]]
        vim.cmd [[syntax match CoterieInboxSection "^# .*$"]]
        vim.cmd [[highlight default link CoterieInboxSection Title]]
    end)
    fold_settled(buf)

    local group = api.nvim_create_augroup("acp_inbox_" .. buf, { clear = true })
    api.nvim_create_autocmd("BufWriteCmd", { group = group, buffer = buf, callback = function() write(buf) end })
    api.nvim_create_autocmd({ "BufEnter", "FocusGained", "CursorHold" }, {
        group = group,
        buffer = buf,
        callback = function(event)
            if vim.bo[buf].modified then return end
            render(buf, false)
            if event.event == "BufEnter" then fold_settled(buf) end
        end,
    })
    vim.keymap.set("n", "<CR>", open, { buffer = buf, desc = "Coterie: open thread" })
end

function M.open()
    local ok, err = pcall(vim.cmd.edit, M.name)
    if not ok then vim.notify("Coterie: " .. tostring(err), vim.log.levels.ERROR) end
end

return M
