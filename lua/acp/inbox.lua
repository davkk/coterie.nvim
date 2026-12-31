local agents = require "acp.agents"
local config = require "acp.config"
local events = require "acp.events"
local history = require "acp.history"
local function registry() return require "acp.registry" end

local api = vim.api
local uv = vim.uv or vim.loop
local M = {}

M.name = "coterie://inbox"

local STALE = 7 * 24 * 3600
local SIGN_NS = api.nvim_create_namespace "acp_inbox_signs"

local SIGNS = {
    question = { text = "?", hl = "CoterieInboxQuestion" },
    failed = { text = "!", hl = "CoterieInboxFailed" },
    working = { text = "*", hl = "CoterieInboxWorking" },
    idle = { text = "-", hl = "CoterieInboxIdle" },
}

local snapshots = {}
local hl_ready = false
local refresh_pending = false
local schedule_refresh

local function ensure_hl()
    if hl_ready then return end
    hl_ready = true
    api.nvim_set_hl(0, "CoterieInboxQuestion", { link = "DiagnosticWarn", default = true })
    api.nvim_set_hl(0, "CoterieInboxFailed", { link = "DiagnosticError", default = true })
    api.nvim_set_hl(0, "CoterieInboxWorking", { link = "DiagnosticOk", default = true })
    api.nvim_set_hl(0, "CoterieInboxIdle", { link = "Comment", default = true })
    api.nvim_set_hl(0, "CoterieInboxUri", { link = "Comment", default = true })
    api.nvim_set_hl(0, "CoterieInboxSection", { link = "Title", default = true })
end

local function store_path() return vim.g.acp_inbox_file or vim.fs.joinpath(vim.fn.stdpath "state", "coterie-inbox.json") end

local function words(text)
    if type(text) ~= "string" then return "" end
    return vim.trim((text:gsub("%s+", " ")))
end

local function canonical_path(p)
    local norm = config.normalize_cwd(p)
    local real = uv.fs_realpath(norm)
    if type(real) == "string" and real ~= "" then
        if #real > 1 then real = real:gsub("/+$", "") end
        return real
    end
    return norm
end

local function project_root(cwd)
    if type(cwd) ~= "string" or cwd == "" then return nil end
    local norm = canonical_path(cwd)
    local root = vim.fs.root(norm, ".git") or norm
    return canonical_path(root)
end

local function canonical_key(id, harness, session_id)
    if type(id) == "string" and id ~= "" then return "id:" .. id end
    if type(session_id) == "string" and session_id ~= "" then
        return "session:" .. (harness or "") .. "\0" .. session_id
    end
end

local function item_aliases(id, harness, session_id, record)
    local out, seen = {}, {}
    local function add(key)
        if type(key) == "string" and key ~= "" and not seen[key] then
            seen[key] = true
            out[#out + 1] = key
        end
    end
    add(canonical_key(id, harness, session_id))
    add(canonical_key(nil, harness, session_id))
    if type(record) == "table" then
        add(canonical_key(record.id, record.harness, record.sessionId))
        add(canonical_key(nil, record.harness, record.sessionId))
        for _, seg in ipairs(record.conversation and record.conversation.segments or {}) do
            if type(seg) == "table" then add(canonical_key(nil, seg.harness, seg.sessionId)) end
        end
    end
    return out
end

local function legacy_ids(session_id, record)
    local out, seen = {}, {}
    local function add(sid)
        if type(sid) == "string" and sid ~= "" and not seen[sid] then
            seen[sid] = true
            out[#out + 1] = sid
        end
    end
    add(session_id)
    if type(record) == "table" then
        add(record.sessionId)
        for _, seg in ipairs(record.conversation and record.conversation.segments or {}) do
            if type(seg) == "table" then add(seg.sessionId) end
        end
    end
    return out
end

local store_cache

local function load_store(fresh)
    local p = store_path()
    local stat = uv.fs_stat(p)
    if not stat then
        store_cache = nil
        return { version = 2, threads = {}, order = {}, legacy = {} }
    end
    local mtime = stat.mtime and (tostring(stat.mtime.sec) .. ":" .. tostring(stat.mtime.nsec)) or ""
    if
        not fresh
        and store_cache
        and store_cache.path == p
        and store_cache.mtime == mtime
        and store_cache.size == stat.size
    then
        return store_cache.data
    end
    local file = io.open(p, "r")
    if not file then return { version = 2, threads = {}, order = {}, legacy = {} } end
    local ok, decoded = pcall(vim.json.decode, file:read "*a")
    file:close()
    if not ok or type(decoded) ~= "table" then return { version = 2, threads = {}, order = {}, legacy = {} } end
    local data
    if decoded.version == 2 and type(decoded.threads) == "table" then
        data = {
            version = 2,
            threads = decoded.threads,
            order = type(decoded.order) == "table" and decoded.order or {},
            legacy = type(decoded.legacy) == "table" and decoded.legacy or {},
        }
    else
        data = { version = 2, threads = {}, order = {}, legacy = decoded }
    end
    if not fresh then store_cache = { path = p, mtime = mtime, size = stat.size, data = data } end
    return data
end

local function save_store(store)
    local p = store_path()
    vim.fn.mkdir(vim.fs.dirname(p), "p")
    local payload = {
        version = 2,
        threads = store.threads or {},
        order = store.order or {},
    }
    if type(store.legacy) == "table" and next(store.legacy) ~= nil then payload.legacy = store.legacy end
    history.write_file(p .. ".tmp-XXXXXX", vim.json.encode(payload), p)
    store_cache = nil
end

local function update_store(mutator)
    local store = load_store(true)
    if mutator(store) then save_store(store) end
end

local function get_mark(store, aliases, raw_ids)
    for _, key in ipairs(aliases) do
        local mark = store.threads[key]
        if type(mark) == "table" then return mark, key end
    end
    for _, sid in ipairs(raw_ids) do
        local old = store.legacy[sid]
        if type(old) == "table" then
            if old.state == "settled" then
                return { settled = true, failed = old.failed or nil }, nil
            elseif old.state == "active" then
                return { settled = false }, nil
            end
        end
    end
    return nil, nil
end

local function set_mark(store, key, aliases, raw_ids, mark)
    for _, alias in ipairs(aliases) do
        if alias ~= key then store.threads[alias] = nil end
    end
    for _, sid in ipairs(raw_ids) do
        store.legacy[sid] = nil
    end
    if not mark or (mark.settled == nil and mark.title == nil and mark.failed == nil) then
        store.threads[key] = nil
    else
        store.threads[key] = {
            settled = mark.settled,
            failed = mark.failed or nil,
            title = mark.title,
        }
    end
end

---@param ref string|{ id?: string, session_id?: string, harness?: string, record?: table }
---@return string?
function M.custom_title(ref)
    if not ref then return nil end
    local id, session_id, harness, record
    if type(ref) == "table" then
        id, session_id, harness, record = ref.id, ref.session_id, ref.harness, ref.record
    elseif type(ref) == "string" and ref ~= "" then
        session_id = ref
    else
        return nil
    end
    local aliases = item_aliases(id, harness, session_id, record)
    local raw_ids = legacy_ids(session_id, record)
    local mark = get_mark(load_store(), aliases, raw_ids)
    local title = mark and words(mark.title) or ""
    return title ~= "" and title or nil
end

---@param ref string|{ id?: string, session_id?: string, harness?: string }
function M.wake(ref)
    if not ref then return end
    local id, session_id, harness
    if type(ref) == "table" then
        id, session_id, harness = ref.id, ref.session_id, ref.harness
    elseif type(ref) == "string" and ref ~= "" then
        session_id = ref
    else
        return
    end
    local key = canonical_key(id, harness, session_id)
    if not key then return end
    local aliases = item_aliases(id, harness, session_id)
    local raw_ids = legacy_ids(session_id)
    local woke = false
    update_store(function(store)
        local mark = get_mark(store, aliases, raw_ids)
        if not mark or mark.settled ~= true then return false end
        set_mark(store, key, aliases, raw_ids, { settled = false, title = mark.title })
        woke = true
        return true
    end)
    if woke then schedule_refresh() end
end

local function sign_kind(status)
    if status == "question" or status == "failed" or status == "working" then return status end
    return "idle"
end

local function collect_threads(root)
    local out, by_key, by_uri, by_sid = {}, {}, {}, {}
    local skipped_keys, skipped_uris, skipped_sids = {}, {}, {}
    local replaced = {}
    local records = history.list()

    for _, record in ipairs(records) do
        for _, seg in ipairs(record.conversation and record.conversation.segments or {}) do
            if type(seg) == "table" and seg.sessionId and seg.sessionId ~= record.sessionId then
                replaced[seg.sessionId] = true
            end
        end
    end

    local function register(item)
        out[#out + 1] = item
        by_key[item.key] = item
        by_uri[item.uri] = item
        if item.session_id then by_sid[(item.harness or "") .. "\0" .. item.session_id] = item end
    end

    for _, session in ipairs(registry().all_sessions()) do
        local info = session.info()
        local status = agents.status(info)
        local open = info.status ~= "dead" or info.exit_failed
        local child = info.read_only or info.parent_token or info.parent_address
        local blank = not child and not info.name and status == "idle" and session.is_empty()
        local uri = agents.buffer_name(info)
        local key = canonical_key(info.token, info.harness, info.session_id) or (uri and ("uri:" .. uri) or nil)
        if child or (open and blank) then
            if key then skipped_keys[key] = true end
            if type(uri) == "string" and uri ~= "" then skipped_uris[uri] = true end
            if info.session_id then skipped_sids[(info.harness or "") .. "\0" .. info.session_id] = true end
        elseif open and type(uri) == "string" and uri:match "^acp://%S+$" and not by_uri[uri] then
            local auto_title = words(info.title or info.name or info.description)
            local item = {
                key = key,
                id = info.token,
                session_id = info.session_id,
                harness = info.harness,
                uri = uri,
                auto_title = auto_title ~= "" and auto_title or "(untitled)",
                status = sign_kind(status),
                live = true,
                replayed = info.replayed == true,
                updated = info.updated_at or os.time(),
                session = session,
            }
            item.aliases = item_aliases(item.id, item.harness, item.session_id)
            item.raw_ids = legacy_ids(item.session_id)
            register(item)
        end
    end

    for _, record in ipairs(records) do
        -- Imported session/list entries have no Coterie buffer; keep them out of the thread list.
        local coterie_thread = record.id or record.buffer or record.conversation or record.transcript
        if coterie_thread and not record.parentAddress and not replaced[record.sessionId] then
            local rec_root = project_root(record.cwd)
            local sid_key = (record.harness or "") .. "\0" .. record.sessionId
            local key = canonical_key(record.id, record.harness, record.sessionId)
            local uri = registry().history_uri(record)
            local skipped = (key and skipped_keys[key]) or skipped_sids[sid_key] or (uri and skipped_uris[uri])
            local live = (key and by_key[key]) or by_sid[sid_key] or (uri and by_uri[uri])
            if live then
                live.record = live.record or record
                if live.auto_title == "(untitled)" then
                    local fallback = words(record.title or record.name)
                    if fallback ~= "" then live.auto_title = fallback end
                end
                live.aliases = item_aliases(live.id, live.harness, live.session_id, live.record)
                live.raw_ids = legacy_ids(live.session_id, live.record)
            elseif not skipped and rec_root == root and uri and not by_uri[uri] and key and not by_key[key] then
                local auto_title = words(record.title or record.name)
                local item = {
                    key = key,
                    id = record.id,
                    session_id = record.sessionId,
                    harness = record.harness,
                    uri = uri,
                    auto_title = auto_title ~= "" and auto_title or "(untitled)",
                    status = "idle",
                    live = false,
                    replayed = false,
                    updated = record.updatedAt or 0,
                    record = record,
                }
                item.aliases = item_aliases(item.id, item.harness, item.session_id, record)
                item.raw_ids = legacy_ids(item.session_id, record)
                register(item)
            end
        end
    end

    return out
end

local function classify(item, mark, now)
    local settled = mark and mark.settled
    if settled == true then
        local failed = item.status == "failed"
        if item.status == "question" or (failed and not mark.failed and not item.replayed) then return false, true end
        return true, false
    end
    if settled == false then return false, false end
    if not item.live and now - (item.updated or 0) > STALE then return true, false end
    return false, false
end

local function build(root)
    local store = load_store()
    local now = os.time()
    local wakes = {}
    local active, settled = {}, {}
    local items = collect_threads(root)

    for _, item in ipairs(items) do
        local mark = get_mark(store, item.aliases, item.raw_ids)
        local is_settled, woken = classify(item, mark, now)
        if woken then wakes[#wakes + 1] = { item = item, title = mark and mark.title or nil } end
        item.settled = is_settled
        local custom_title = mark and words(mark.title) or ""
        item.rendered_title = custom_title ~= "" and custom_title or item.auto_title
        if is_settled then
            settled[#settled + 1] = item
        else
            active[#active + 1] = item
        end
    end

    if #wakes > 0 then
        update_store(function(fresh)
            for _, wake in ipairs(wakes) do
                local current = get_mark(fresh, wake.item.aliases, wake.item.raw_ids)
                set_mark(fresh, wake.item.key, wake.item.aliases, wake.item.raw_ids, {
                    settled = false,
                    title = current and current.title or wake.title,
                })
            end
            return true
        end)
    end

    local saved_order = type(store.order[root]) == "table" and store.order[root] or {}
    local rank = {}
    for i, key in ipairs(saved_order) do
        if type(key) == "string" and not rank[key] then rank[key] = i end
    end
    local function item_rank(item)
        for _, alias in ipairs(item.aliases) do
            if rank[alias] then return rank[alias] end
        end
    end

    local unranked, ranked = {}, {}
    for _, item in ipairs(active) do
        local r = item_rank(item)
        if r then
            item._rank = r
            ranked[#ranked + 1] = item
        else
            unranked[#unranked + 1] = item
        end
    end
    table.sort(unranked, function(a, b)
        if a.updated ~= b.updated then return a.updated > b.updated end
        return a.key < b.key
    end)
    table.sort(ranked, function(a, b)
        if a._rank ~= b._rank then return a._rank < b._rank end
        return a.key < b.key
    end)
    local ordered_active = {}
    vim.list_extend(ordered_active, unranked)
    vim.list_extend(ordered_active, ranked)

    table.sort(settled, function(a, b)
        if a.updated ~= b.updated then return a.updated > b.updated end
        return a.key < b.key
    end)

    local lines, by_uri = {}, {}
    local function append_item(item)
        lines[#lines + 1] = item.uri .. "  " .. item.rendered_title
        by_uri[item.uri] = item
    end

    for _, item in ipairs(ordered_active) do
        append_item(item)
    end
    if #settled > 0 then
        if #ordered_active > 0 then lines[#lines + 1] = "" end
        lines[#lines + 1] = "# settled"
        for _, item in ipairs(settled) do
            append_item(item)
        end
    end

    return lines, {
        root = root,
        items = items,
        by_uri = by_uri,
    }
end

local function decorate_rows(buf, lines, snapshot)
    ensure_hl()
    api.nvim_buf_clear_namespace(buf, SIGN_NS, 0, -1)
    for row, line in ipairs(lines) do
        local item = snapshot.by_uri[line:match "^acp://%S+"]
        if item then
            local spec = SIGNS[item.status] or SIGNS.idle
            api.nvim_buf_set_extmark(buf, SIGN_NS, row - 1, 0, {
                end_col = #item.uri,
                hl_group = "CoterieInboxUri",
                sign_text = spec.text,
                sign_hl_group = spec.hl,
                priority = 10,
            })
        end
    end
end

function M._foldexpr(lnum)
    local line = vim.fn.getline(lnum)
    if line:match "^#%s+settled%s*$" then return ">1" end
    for row = lnum - 1, 1, -1 do
        if vim.fn.getline(row):match "^#%s+settled%s*$" then return "1" end
    end
    return "0"
end

function M._foldtext()
    local count = math.max(0, vim.v.foldend - vim.v.foldstart)
    return ("+-- %d settled"):format(count)
end

local function settled_header_line(buf)
    local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
    for i, line in ipairs(lines) do
        if line:match "^#%s+settled%s*$" then return i end
    end
end

local FOLDEXPR = "v:lua.require'acp.inbox'._foldexpr(v:lnum)"

local function setup_window(win, close_settled)
    if not api.nvim_win_is_valid(win) then return end
    api.nvim_win_call(win, function()
        local fresh = vim.wo[0][0].foldexpr ~= FOLDEXPR
        vim.wo[0][0].wrap = true
        vim.wo[0][0].linebreak = true
        vim.wo[0][0].breakindent = true
        vim.wo[0][0].signcolumn = "yes:1"
        vim.wo[0][0].foldmethod = "expr"
        vim.wo[0][0].foldexpr = FOLDEXPR
        vim.wo[0][0].foldtext = "v:lua.require'acp.inbox'._foldtext()"
        vim.wo[0][0].foldenable = true
        if fresh or close_settled then
            vim.wo[0][0].foldlevel = 0
            vim.cmd "silent! normal! zx"
            local header = settled_header_line(api.nvim_win_get_buf(win))
            if header and header < vim.fn.line "$" then vim.cmd(("silent! %dfoldclose"):format(header)) end
        end
    end)
end

local function capture_views(buf)
    local views = {}
    local old_header = settled_header_line(buf)
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        if api.nvim_win_is_valid(win) then
            api.nvim_win_call(win, function()
                local pos = api.nvim_win_get_cursor(win)
                local line = api.nvim_buf_get_lines(buf, pos[1] - 1, pos[1], false)[1] or ""
                local settled_open = false
                if old_header then settled_open = vim.fn.foldclosed(old_header) == -1 end
                views[win] = {
                    row = pos[1],
                    col = pos[2],
                    uri = line:match "^(acp://%S+)",
                    settled_open = settled_open,
                }
            end)
        end
    end
    return views
end

local function restore_views(buf, views, lines, force_close)
    local uri_row = {}
    local new_header
    for i, line in ipairs(lines) do
        local uri = line:match "^(acp://%S+)"
        if uri then uri_row[uri] = i end
        if not new_header and line:match "^#%s+settled%s*$" then new_header = i end
    end
    local max_row = math.max(1, #lines)
    for win, view in pairs(views) do
        if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
            api.nvim_win_call(win, function()
                if new_header and new_header < max_row then
                    vim.cmd "silent! normal! zx"
                    if not force_close and view.settled_open then
                        vim.cmd(("silent! %dfoldopen"):format(new_header))
                    else
                        vim.cmd(("silent! %dfoldclose"):format(new_header))
                    end
                end
                local target_row = (view.uri and uri_row[view.uri]) or math.min(view.row, max_row)
                local target_line = lines[target_row] or ""
                local target_col = math.min(view.col, math.max(0, #target_line - 1))
                pcall(api.nvim_win_set_cursor, win, { target_row, target_col })
            end)
        end
    end
end

local function render(buf, opts)
    opts = opts or {}
    if not api.nvim_buf_is_valid(buf) then return end
    local root = project_root(vim.fn.getcwd())
    local lines, snapshot = build(root)
    snapshots[buf] = snapshot

    local current = api.nvim_buf_get_lines(buf, 0, -1, false)
    if vim.deep_equal(lines, current) then
        decorate_rows(buf, lines, snapshot)
        vim.bo[buf].modified = false
        return
    end

    local views = capture_views(buf)
    local levels = vim.bo[buf].undolevels
    if opts.initial then
        vim.bo[buf].undolevels = -1
    elseif opts.keep_undo then
        api.nvim_buf_call(buf, function() pcall(vim.cmd.undojoin) end)
    end
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    if opts.initial then vim.bo[buf].undolevels = levels end
    decorate_rows(buf, lines, snapshot)
    vim.bo[buf].modified = false
    restore_views(buf, views, lines, opts.initial)
end

local function parse(lines, snapshot)
    local seen, active_order, in_settled = {}, {}, false
    for row, line in ipairs(lines) do
        if line:match "^#%s+settled%s*$" then
            in_settled = true
        elseif line:match "%S" then
            local uri, rest = line:match "^(acp://%S+)%s*(.*)$"
            local item = uri and snapshot.by_uri[uri] or nil
            if not item then return nil, ("line %d is not a known thread"):format(row) end
            if seen[uri] then return nil, ("line %d duplicates %s"):format(row, uri) end
            seen[uri] = { settled = in_settled, title = words(rest) }
            if not in_settled then active_order[#active_order + 1] = item.key end
        end
    end
    return seen, active_order
end

local function close_settled_item(item)
    if item.session and type(item.session.close) == "function" then
        local ok, err = pcall(item.session.close)
        if not ok then
            vim.notify("Coterie: could not close settled session: " .. tostring(err), vim.log.levels.WARN)
        end
    end
    for _, buf in ipairs(api.nvim_list_bufs()) do
        if api.nvim_buf_is_valid(buf) and api.nvim_buf_get_name(buf) == item.uri then
            pcall(api.nvim_buf_delete, buf, { force = true })
        end
    end
end

local function write(buf)
    local snapshot = snapshots[buf]
    if not snapshot then return end
    local seen, active_order = parse(api.nvim_buf_get_lines(buf, 0, -1, false), snapshot)
    if not seen then return vim.notify("Coterie: " .. tostring(active_order), vim.log.levels.ERROR) end

    local kept_question = {}
    local to_close = {}
    local title_changed = false
    update_store(function(store)
        for _, item in ipairs(snapshot.items) do
            local line = seen[item.uri]
            local existing = get_mark(store, item.aliases, item.raw_ids)
            local next_mark = {
                settled = existing and existing.settled,
                failed = existing and existing.failed or nil,
                title = existing and existing.title or nil,
            }
            local current_status = item.status
            if item.session then
                local ok, live_info = pcall(item.session.info)
                if ok and type(live_info) == "table" then current_status = sign_kind(agents.status(live_info)) end
            end
            if not line or line.settled then
                if not item.settled then
                    if current_status == "question" then
                        next_mark.settled = false
                        next_mark.failed = nil
                        local label = (line and line.title ~= "" and line.title) or item.rendered_title
                        kept_question[#kept_question + 1] = label
                    else
                        next_mark.settled = true
                        next_mark.failed = current_status == "failed" or nil
                        to_close[#to_close + 1] = item
                    end
                end
            else
                if item.settled then
                    next_mark.settled = false
                    next_mark.failed = nil
                end
            end
            if line and line.title ~= item.rendered_title then
                title_changed = true
                if line.title == "" or line.title == "(untitled)" then
                    next_mark.title = nil
                else
                    next_mark.title = line.title
                end
            end
            set_mark(store, item.key, item.aliases, item.raw_ids, next_mark)
        end
        store.order[snapshot.root] = #active_order > 0 and active_order or nil
        return true
    end)

    for _, item in ipairs(to_close) do
        close_settled_item(item)
    end

    render(buf, { keep_undo = true })
    if title_changed then events.emit "inbox_titles_changed" end
    if #kept_question == 1 then
        vim.notify(
            ("Coterie: kept %q active — answer or decline its question first."):format(kept_question[1]),
            vim.log.levels.INFO
        )
    elseif #kept_question > 1 then
        vim.notify(
            ("Coterie: kept %d threads active — answer or decline their questions first."):format(#kept_question),
            vim.log.levels.INFO
        )
    end
end

schedule_refresh = function()
    if refresh_pending or next(snapshots) == nil then return end
    refresh_pending = true
    vim.schedule(function()
        refresh_pending = false
        for buf in pairs(snapshots) do
            if not api.nvim_buf_is_valid(buf) then
                snapshots[buf] = nil
            elseif not vim.bo[buf].modified then
                render(buf)
            end
        end
    end)
end

events.on("state_changed", schedule_refresh)

function M.read(buf)
    ensure_hl()
    vim.bo[buf].buftype = "acwrite"
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].swapfile = false
    vim.bo[buf].undofile = false
    vim.bo[buf].filetype = "coterie-inbox"
    vim.bo[buf].syntax = "coterie-inbox"

    api.nvim_buf_call(buf, function()
        vim.cmd [[syntax clear]]
        vim.cmd [[syntax match CoterieInboxSection "^# .*$"]]
    end)

    render(buf, { initial = true })

    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        setup_window(win, true)
    end

    local group = api.nvim_create_augroup("acp_inbox_" .. buf, { clear = true })
    api.nvim_create_autocmd("TextChanged", {
        group = group,
        buffer = buf,
        callback = function() decorate_rows(buf, api.nvim_buf_get_lines(buf, 0, -1, false), snapshots[buf]) end,
    })
    api.nvim_create_autocmd("BufWriteCmd", {
        group = group,
        buffer = buf,
        callback = function() write(buf) end,
    })
    api.nvim_create_autocmd("BufWinEnter", {
        group = group,
        buffer = buf,
        callback = function() setup_window(api.nvim_get_current_win(), false) end,
    })
    api.nvim_create_autocmd({ "BufEnter", "FocusGained", "CursorHold" }, {
        group = group,
        buffer = buf,
        callback = function()
            if vim.bo[buf].modified then return end
            render(buf)
        end,
    })
    api.nvim_create_autocmd("BufWipeout", {
        group = group,
        buffer = buf,
        callback = function() snapshots[buf] = nil end,
    })
end

function M.open()
    local ok, err = pcall(vim.cmd.edit, M.name)
    if not ok then
        vim.notify("Coterie: " .. tostring(err), vim.log.levels.ERROR)
        return
    end
    local buf = api.nvim_get_current_buf()
    if api.nvim_buf_get_name(buf) == M.name and not snapshots[buf] then M.read(buf) end
end

return M
