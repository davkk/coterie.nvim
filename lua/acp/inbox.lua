local agents = require "acp.agents"
local config = require "acp.config"
local conversation = require "acp.conversation"
local events = require "acp.events"
local history = require "acp.history"
local function registry() return require "acp.registry" end
local function winbar() return require "acp.winbar" end

local api = vim.api
local uv = vim.uv or vim.loop
local M = {}

M.name = "coterie://inbox"

local STALE = 7 * 24 * 3600
local SIGN_NS = api.nvim_create_namespace "acp_inbox_signs"
local SEP = " · "
local INDENT = "    "

local SIGNS = {
    question = { text = "?", hl = "CoterieInboxQuestion" },
    failed = { text = "!", hl = "CoterieInboxFailed" },
    done = { text = ">", hl = "CoterieInboxDone" },
    working = { text = "*", hl = "CoterieInboxWorking" },
    idle = { text = "", hl = "CoterieInboxIdle" },
}

local STATUS_RANK = {
    idle = 1,
    done = 2,
    working = 3,
    failed = 4,
    question = 5,
}

local ATTENTION_RANK = {
    idle = 1,
    working = 2,
    done = 3,
    failed = 4,
    question = 5,
}

local snapshots = {}
local fork_pending = {}
local creating = {}
local prune_pending = {}
local hover_preview
local hl_ready = false
local refresh_pending = false
local schedule_refresh
local parse
local spec_label

local function ensure_hl()
    if hl_ready then return end
    hl_ready = true
    api.nvim_set_hl(0, "CoterieInboxQuestion", { link = "DiagnosticWarn", default = true })
    api.nvim_set_hl(0, "CoterieInboxFailed", { link = "DiagnosticError", default = true })
    api.nvim_set_hl(0, "CoterieInboxWorking", { link = "DiagnosticOk", default = true })
    api.nvim_set_hl(0, "CoterieInboxDone", { link = "DiagnosticInfo", default = true })
    api.nvim_set_hl(0, "CoterieInboxIdle", { link = "Comment", default = true })
    api.nvim_set_hl(0, "CoterieInboxUri", { link = "Identifier", default = true })
    api.nvim_set_hl(0, "CoterieInboxMeta", { link = "Comment", default = true })
    api.nvim_set_hl(0, "CoterieInboxSection", { link = "Title", bold = true, default = true })
    api.nvim_set_hl(0, "CoterieInboxDraftKey", { link = "Identifier", default = true })
    api.nvim_set_hl(0, "CoterieInboxDraftMeta", { link = "Comment", default = true })
    api.nvim_set_hl(0, "CoterieInboxDraftError", { link = "DiagnosticError", default = true })
end

local function store_path() return vim.g.acp_inbox_file or vim.fs.joinpath(vim.fn.stdpath "state", "coterie-inbox.json") end

local function words(text)
    if type(text) ~= "string" then return "" end
    return vim.trim((text:gsub("%s+", " ")))
end

local function sanitize(text)
    if type(text) ~= "string" then return "" end
    text = text:gsub("[\r\n\t]+", " ")
    text = text:gsub("\194\183", "-")
    text = text:gsub("\226\128\148", "-"):gsub("\226\128\147", "-")
    text = text:gsub("[\226\128\152\226\128\153]", "'"):gsub("[\226\128\156\226\128\157]", '"')
    text = text:gsub("\226\128\166", "...")
    -- Collapse each non-ASCII run to one "?": Lua patterns are byte-wise,
    -- so a per-byte replacement turned one em dash into "???".
    text = text:gsub("[^\x20-\x7E]+", "?")
    return words(text)
end

local function preview_lines(text)
    if type(text) ~= "string" or text == "" then return {} end
    local lines = {}
    for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
        lines[#lines + 1] = sanitize(line)
    end
    while lines[1] == "" do
        table.remove(lines, 1)
    end
    while lines[#lines] == "" do
        lines[#lines] = nil
    end
    return lines
end

local function close_hover_preview()
    local p = hover_preview
    if not p then return end
    hover_preview = nil
    local cur = api.nvim_get_current_win()
    if p.win and api.nvim_win_is_valid(p.win) then pcall(api.nvim_win_close, p.win, true) end
    if p.buf and api.nvim_buf_is_valid(p.buf) then pcall(api.nvim_buf_delete, p.buf, { force = true }) end
    if cur == p.win and p.source_win and api.nvim_win_is_valid(p.source_win) then
        pcall(api.nvim_set_current_win, p.source_win)
    end
end

local function item_at_cursor(buf)
    local snapshot = snapshots[buf]
    if not snapshot or not snapshot.all_by_uri then return nil end
    local uri = api.nvim_get_current_line():match "^%s*(acp://%S+)"
    return uri and snapshot.all_by_uri[uri] or nil
end

local function trim_num(text) return (text:gsub("%.0$", "")) end

local function token_label(n)
    n = math.floor(n)
    if n < 1000 then return tostring(n) end
    if n >= 1000000 then return trim_num(("%.1f"):format(n / 1000000)) .. "M" end
    return trim_num(("%.1f"):format(n / 1000)) .. "k"
end

local function context_label(usage)
    if type(usage) ~= "table" then return nil end
    local used = math.max(0, tonumber(usage.used) or 0)
    local size = math.max(0, tonumber(usage.size) or 0)
    if used <= 0 and size <= 0 then return nil end
    if size <= 0 then return "context " .. token_label(used) end
    local pct = used / size * 100
    local pct_text = pct < 10 and trim_num(("%.1f"):format(pct)) or ("%.0f"):format(pct)
    return ("context %s%% (%s/%s)"):format(pct_text, token_label(used), token_label(size))
end

local function meta_scalar(value)
    if type(value) ~= "string" and type(value) ~= "number" then return nil end
    local text = sanitize(tostring(value))
    return text ~= "" and text or nil
end

local function hover_meta(item)
    if type(item) ~= "table" then return nil end
    local info = type(item.info) == "table" and item.info or nil
    local record = type(item.record) == "table" and item.record or nil
    local function pick(field, label_field)
        local value = meta_scalar(item[field])
        if value then return value end
        value = label_field and meta_scalar(info and info[label_field]) or nil
        if value then return value end
        value = meta_scalar(info and info[field])
        if value then return value end
        return meta_scalar(record and record[field])
    end
    local parts = {}
    for _, part in ipairs {
        pick "harness",
        pick("model", "model_label"),
        pick("effort", "effort_label"),
        context_label(item.usage or (info and info.usage) or (record and record.usage)),
    } do
        if part then parts[#parts + 1] = part end
    end
    if #parts == 0 then return nil end
    return table.concat(parts, SEP)
end

local function hover_lines(item)
    local lines = {}
    local meta = hover_meta(item)
    local body = preview_lines(item.preview)
    if meta then
        lines[#lines + 1] = meta
        if #body > 0 then lines[#lines + 1] = "" end
    end
    vim.list_extend(lines, body)
    return lines, meta
end

local function preview_under_cursor(buf)
    local p = hover_preview
    if p then
        if p.win and api.nvim_win_is_valid(p.win) then
            api.nvim_set_current_win(p.win)
            return true
        end
        close_hover_preview()
        return true
    end
    if api.nvim_get_current_buf() ~= buf then return false end
    local item = item_at_cursor(buf)
    if not item then return false end
    local lines, meta = hover_lines(item)
    if #lines == 0 then return false end
    local title = sanitize(item.rendered_title or "")
    if title == "" then title = "Session" end
    local src_win = api.nvim_get_current_win()
    local pos = api.nvim_win_get_cursor(src_win)
    local pbuf, pwin = vim.lsp.util.open_floating_preview(lines, "text", {
        wrap = true,
        title = " " .. title .. " ",
        close_events = {},
    })
    if not pbuf or not pwin then return false end
    api.nvim_set_option_value("winhighlight", "Normal:NormalFloat", { scope = "local", win = pwin })
    hover_preview = {
        win = pwin,
        buf = pbuf,
        source_win = src_win,
        source_buf = buf,
        uri = item.uri,
        preview = item.preview,
        title = item.rendered_title,
        meta = meta,
        anchor = { pos[1], pos[2] },
    }
    local popts = { buffer = pbuf, nowait = true, silent = true }
    vim.keymap.set("n", "q", close_hover_preview, popts)
    vim.keymap.set("n", "<C-c>", close_hover_preview, popts)
    vim.keymap.set("n", "K", close_hover_preview, popts)
    return true
end

local function age_label(updated, now)
    if type(updated) ~= "number" or updated <= 0 then return nil end
    local delta = math.max(0, (now or os.time()) - updated)
    if delta < 60 then return "now" end
    if delta < 3600 then return ("%dm"):format(math.floor(delta / 60)) end
    if delta < 86400 then return ("%dh"):format(math.floor(delta / 3600)) end
    return ("%dd"):format(math.floor(delta / 86400))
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
        return { version = 2, threads = {}, order = {}, parents = {}, legacy = {} }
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
    if not file then return { version = 2, threads = {}, order = {}, parents = {}, legacy = {} } end
    local ok, decoded = pcall(vim.json.decode, file:read "*a")
    file:close()
    if not ok or type(decoded) ~= "table" then
        return { version = 2, threads = {}, order = {}, parents = {}, legacy = {} }
    end
    local data
    if decoded.version == 2 and type(decoded.threads) == "table" then
        data = {
            version = 2,
            threads = decoded.threads,
            order = type(decoded.order) == "table" and decoded.order or {},
            parents = type(decoded.parents) == "table" and decoded.parents or {},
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
    if type(store.parents) == "table" and next(store.parents) ~= nil then payload.parents = store.parents end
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

local function mark_empty(mark)
    return not mark
        or (
            mark.settled == nil
            and mark.title == nil
            and mark.failed == nil
            and mark.done == nil
            and mark.status == nil
        )
end

local function set_mark(store, key, aliases, raw_ids, mark)
    for _, alias in ipairs(aliases) do
        if alias ~= key then store.threads[alias] = nil end
    end
    for _, sid in ipairs(raw_ids) do
        store.legacy[sid] = nil
    end
    if mark_empty(mark) then
        store.threads[key] = nil
    else
        store.threads[key] = {
            settled = mark.settled,
            failed = mark.failed or nil,
            title = mark.title,
            done = mark.done == true or nil,
            status = mark.status,
        }
    end
end

local function mark_differs(a, b)
    a = type(a) == "table" and a or {}
    for _, field in ipairs { "settled", "failed", "title", "done", "status" } do
        local av, bv = a[field], b[field]
        if field == "done" then
            av = av == true or nil
            bv = bv == true or nil
        end
        if av ~= bv then return true end
    end
    return false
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
        if not mark then return false end
        if mark.settled ~= true then return false end
        set_mark(store, key, aliases, raw_ids, {
            settled = false,
            done = nil,
            failed = nil,
            title = mark.title,
            status = mark.status,
        })
        woke = true
        return true
    end)
    if woke then schedule_refresh() end
end

local function sign_kind(status)
    if status == "question" or status == "failed" or status == "working" then return status end
    return "idle"
end

local function counted_child(info)
    if type(info) ~= "table" then return false end
    local status = agents.status(info)
    if status == "failed" then return false end
    return not info.read_only or info.working == true or status == "question"
end

local function hidden_child(child) return child.settled or (child.auto_child and not child.counted) end

local function session_last_text(session)
    if type(session) ~= "table" or type(session.last_agent_text) ~= "function" then return nil end
    local ok, text = pcall(session.last_agent_text)
    return ok and type(text) == "string" and text ~= "" and text or nil
end

local function preview_text(item, info, status)
    if type(info) == "table" then
        local q = type(info.questions) == "table" and info.questions or nil
        if q and (tonumber(q.pending) or 0) > 0 and type(q.message) == "string" and q.message ~= "" then
            return q.message
        end
        if status == "working" then
            if type(info.phase) == "string" and info.phase ~= "" then return info.phase end
            local last = session_last_text(item.session)
            if last then return last end
            return ""
        end
        if type(info.error) == "string" and info.error ~= "" then return info.error end
    end
    if item.session then
        local last = session_last_text(item.session)
        if last then return last end
    end
    if item.record then
        local transcript = conversation.read_transcript(item.record.transcript)
        if transcript and type(transcript.last) == "string" and transcript.last ~= "" then return transcript.last end
    end
    return ""
end

local function collect_threads(root)
    local items, by_key, by_uri, by_sid = {}, {}, {}, {}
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
        items[#items + 1] = item
        if item.key then by_key[item.key] = item end
        if item.uri then by_uri[item.uri] = item end
        if item.session_id then by_sid[(item.harness or "") .. "\0" .. item.session_id] = item end
    end

    for _, session in ipairs(registry().all_sessions()) do
        local ok, info = pcall(session.info)
        if ok and type(info) == "table" and not info.draft then
            local status = sign_kind(agents.status(info))
            local open = info.status ~= "dead" or info.exit_failed
            local child_link = info.read_only or info.parent_token or info.parent_address
            local blank = not child_link
                and not info.name
                and not info.title
                and status == "idle"
                and session.is_empty()
            local uri = agents.buffer_name(info)
            local key = canonical_key(info.token, info.harness, info.session_id) or (uri and ("uri:" .. uri) or nil)
            if open and not blank and type(uri) == "string" and uri:match "^acp://%S+$" then
                local auto_title = words(info.title or info.name or info.description)
                local item = {
                    key = key,
                    id = info.token,
                    session_id = info.session_id,
                    harness = info.harness,
                    name = info.name,
                    uri = uri,
                    auto_title = auto_title ~= "" and auto_title
                        or (info.read_only and "subagent")
                        or ((info.parent_token or info.parent_address) and "worker")
                        or "(untitled)",
                    status = status,
                    live = true,
                    replayed = info.replayed == true,
                    loading = info.conn == "loading"
                        or info.phase == "loading"
                        or info.status == "loading"
                        or info.status == "starting",
                    updated = info.updated_at or os.time(),
                    session = session,
                    info = info,
                    model = info.model or info.model_label,
                    effort = info.effort or info.effort_label,
                    usage = info.usage,
                    visible = info.buf ~= nil and api.nvim_get_current_buf() == info.buf,
                    is_child = child_link ~= nil,
                    auto_child = child_link ~= nil,
                    counted = child_link ~= nil and counted_child(info),
                    parent_ref = child_link and (info.parent_token or info.parent_address) or nil,
                }
                item.aliases = item_aliases(item.id, item.harness, item.session_id)
                item.raw_ids = legacy_ids(item.session_id)
                item.preview = preview_text(item, info, status)
                register(item)
            elseif blank then
                if key then skipped_keys[key] = true end
                if type(uri) == "string" and uri ~= "" then skipped_uris[uri] = true end
                if info.session_id then skipped_sids[(info.harness or "") .. "\0" .. info.session_id] = true end
            end
        end
    end

    local root_cache = {}
    local function cached_project_root(cwd)
        if type(cwd) == "string" and cwd ~= "" then
            local cached = root_cache[cwd]
            if cached == nil then
                cached = project_root(cwd) or false
                root_cache[cwd] = cached
            end
            return cached or nil
        end
        return project_root(cwd)
    end

    for _, record in ipairs(records) do
        local coterie_thread = record.id or record.buffer or record.conversation or record.transcript
        if coterie_thread and not replaced[record.sessionId] then
            local rec_root = cached_project_root(record.cwd)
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
            elseif not skipped and record.parentAddress and uri and not by_uri[uri] and key and not by_key[key] then
                local auto_title = words(record.title or record.name)
                local item = {
                    key = key,
                    id = record.id,
                    session_id = record.sessionId,
                    harness = record.harness,
                    uri = uri,
                    auto_title = auto_title ~= "" and auto_title or "worker",
                    status = "idle",
                    live = false,
                    replayed = false,
                    updated = record.updatedAt or 0,
                    record = record,
                    model = record.model,
                    effort = record.effort,
                    usage = record.usage,
                    is_child = true,
                    auto_child = true,
                    parent_ref = record.parentAddress,
                }
                item.aliases = item_aliases(item.id, item.harness, item.session_id, record)
                item.raw_ids = legacy_ids(item.session_id, record)
                item.preview = preview_text(item, nil, "idle")
                register(item)
            elseif
                not skipped
                and not record.parentAddress
                and rec_root == root
                and uri
                and not by_uri[uri]
                and key
                and not by_key[key]
            then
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
                    model = record.model,
                    effort = record.effort,
                    usage = record.usage,
                    is_child = false,
                }
                item.aliases = item_aliases(item.id, item.harness, item.session_id, record)
                item.raw_ids = legacy_ids(item.session_id, record)
                item.preview = preview_text(item, nil, "idle")
                register(item)
            end
        end
    end

    local store_parents = load_store().parents or {}
    for _, item in ipairs(items) do
        if not item.is_child then
            local stored_parent
            for _, alias in ipairs(item.aliases or {}) do
                if type(store_parents[alias]) == "string" and store_parents[alias] ~= "" then
                    stored_parent = store_parents[alias]
                    break
                end
            end
            if stored_parent then
                item.is_child = true
                item.auto_child = item.auto_child == true
                item.parent_ref = stored_parent
            end
        end
    end

    local lookup = {}
    for _, item in ipairs(items) do
        local keys = {}
        if item.key then keys[#keys + 1] = item.key end
        if item.id then keys[#keys + 1] = item.id end
        if item.name then keys[#keys + 1] = item.name end
        if item.session_id then keys[#keys + 1] = item.session_id end
        if item.uri then keys[#keys + 1] = item.uri end
        for _, alias in ipairs(item.aliases or {}) do
            keys[#keys + 1] = alias
        end
        for _, key in ipairs(keys) do
            if not lookup[key] then lookup[key] = item end
        end
    end
    local roots = {}
    for _, item in ipairs(items) do
        local parent = item.is_child and item.parent_ref and lookup[item.parent_ref] or nil
        if parent and parent ~= item then
            item.parent = parent
            parent.children = parent.children or {}
            parent.children[#parent.children + 1] = item
        else
            roots[#roots + 1] = item
        end
    end
    return roots
end

local function advance_mark(mark, item)
    local m = {
        settled = mark.settled,
        failed = mark.failed,
        title = mark.title,
        done = mark.done == true or nil,
        status = mark.status,
    }
    local cur = item.status
    local transient = item.replayed == true or item.loading == true
    local new_failure = cur == "failed" and not mark.failed and not transient
    local completed = item.live and mark.status == "working" and cur == "idle" and not transient

    if not transient and m.settled == true and (cur == "question" or new_failure) then m.settled = false end

    if not transient then
        if cur == "working" or cur == "question" or cur == "failed" then
            m.done = nil
        elseif cur == "idle" then
            if completed and not m.settled and not item.visible then m.done = true end
        end
        if m.settled == true then m.done = nil end
    end

    if item.live and not transient then
        m.status = cur
        m.failed = cur == "failed" or nil
    end

    item.settled = m.settled == true
    item.done = (not item.settled) and m.done == true

    local own = cur
    if cur == "idle" and item.done then own = "done" end
    item.own_status = own
    local aggregate = own
    for _, child in ipairs(item.children or {}) do
        if not hidden_child(child) and STATUS_RANK[child.sign] > STATUS_RANK[aggregate] then aggregate = child.sign end
    end
    item.sign = aggregate
    item.unseen = item.done
    for _, child in ipairs(item.children or {}) do
        if not hidden_child(child) and child.unseen then item.unseen = true end
    end
    return m
end

local function process_item(item, changed, store)
    for _, child in ipairs(item.children or {}) do
        process_item(child, changed, store)
    end
    local mark = get_mark(store, item.aliases, item.raw_ids) or {}
    local next_mark = advance_mark(mark, item)
    if mark_differs(mark, next_mark) then changed[#changed + 1] = { item = item, mark = next_mark } end
    if not item.live and not item.settled and item.updated > 0 and os.time() - item.updated > STALE then
        item.settled = true
        item.done = false
        item.unseen = false
    end
end

local function sort_children(children)
    local out = {}
    for _, child in ipairs(children or {}) do
        out[#out + 1] = child
    end
    table.sort(out, function(a, b)
        local ar, br = ATTENTION_RANK[a.sign] or 0, ATTENTION_RANK[b.sign] or 0
        if ar ~= br then return ar > br end
        if a.updated ~= b.updated then return a.updated > b.updated end
        return a.key < b.key
    end)
    return out
end

local function build(root)
    local store = load_store()
    local now = os.time()
    local roots = collect_threads(root)
    local changed = {}

    for _, item in ipairs(roots) do
        process_item(item, changed, store)
    end

    if #changed > 0 then
        update_store(function(fresh)
            for _, entry in ipairs(changed) do
                local item = entry.item
                set_mark(fresh, item.key, item.aliases, item.raw_ids, entry.mark)
            end
            return true
        end)
    end

    local rank = {}
    local saved_order = type(store.order[root]) == "table" and store.order[root] or {}
    for i, key in ipairs(saved_order) do
        if type(key) == "string" and not rank[key] then rank[key] = i end
    end
    local function item_rank(item)
        for _, alias in ipairs(item.aliases) do
            if rank[alias] then return rank[alias] end
        end
    end

    local active, ranked = {}, {}
    for _, item in ipairs(roots) do
        if not item.settled then
            local r = item_rank(item)
            if r then
                item._rank = r
                ranked[#ranked + 1] = item
            else
                active[#active + 1] = item
            end
        end
    end
    table.sort(active, function(a, b)
        if a.updated ~= b.updated then return a.updated > b.updated end
        return a.key < b.key
    end)
    table.sort(ranked, function(a, b)
        if a._rank ~= b._rank then return a._rank < b._rank end
        return a.key < b.key
    end)
    local ordered_active = {}
    vim.list_extend(ordered_active, active)
    vim.list_extend(ordered_active, ranked)
    for i, item in ipairs(ordered_active) do
        item._seq = i
    end

    local unsettled, settled_items = {}, {}
    local counts = { needs = 0, failed = 0, working = 0 }
    for _, item in ipairs(roots) do
        if item.settled then
            settled_items[#settled_items + 1] = item
        else
            unsettled[#unsettled + 1] = item
            if item.sign == "question" or item.sign == "done" then
                counts.needs = counts.needs + 1
            elseif item.sign == "failed" then
                counts.failed = counts.failed + 1
            else
                counts.working = counts.working + 1
            end
        end
    end

    local function attach_mark_titles()
        local store_now = load_store()
        local function set_titles(item)
            local mark = get_mark(store_now, item.aliases, item.raw_ids)
            local title = mark and words(mark.title) or ""
            item.mark_title = title ~= "" and title or nil
            item.rendered_title = item.mark_title or item.auto_title
            for _, child in ipairs(item.children or {}) do
                set_titles(child)
            end
        end
        for _, item in ipairs(roots) do
            set_titles(item)
        end
    end
    attach_mark_titles()

    local function sort_group(list)
        table.sort(list, function(a, b)
            local as, bs = a._seq or math.huge, b._seq or math.huge
            if as ~= bs then return as < bs end
            if a.updated ~= b.updated then return a.updated > b.updated end
            return a.key < b.key
        end)
    end
    table.sort(unsettled, function(a, b)
        local ar, br = ATTENTION_RANK[a.sign] or 0, ATTENTION_RANK[b.sign] or 0
        if ar ~= br then return ar > br end
        if a.updated ~= b.updated then return a.updated > b.updated end
        local arn, brn = a._rank or math.huge, b._rank or math.huge
        if arn ~= brn then return arn < brn end
        return a.key < b.key
    end)
    sort_group(settled_items)

    local lines, rows, by_uri, all_by_uri = {}, {}, {}, {}
    local function add(text, meta)
        lines[#lines + 1] = text
        if meta then rows[#lines] = meta end
    end

    local function render_item(item, depth, show_settled_children)
        local indent = string.rep(INDENT, depth)
        local title = sanitize(item.rendered_title or "")
        if title == "" then title = "(untitled)" end
        local line = indent .. item.uri .. " " .. title
        local spec = SIGNS[item.sign] or SIGNS.idle
        local meta = {
            item = item,
            sign = spec.text,
            sign_hl = spec.hl,
            uri_start = #indent + 1,
            uri_end = #indent + #item.uri,
        }
        add(line, meta)
        all_by_uri[item.uri] = item
        if depth == 0 then by_uri[item.uri] = item end
        for _, child in ipairs(sort_children(item.children)) do
            if show_settled_children or not hidden_child(child) then
                render_item(child, depth + 1, show_settled_children)
            end
        end
    end

    local function add_section(name, list)
        if #list == 0 then return end
        if #lines > 0 then add "" end
        add("# " .. name)
        add ""
        for _, item in ipairs(list) do
            render_item(item, 0, true)
        end
    end
    for _, item in ipairs(unsettled) do
        render_item(item, 0, false)
    end
    add_section("settled", settled_items)

    return lines,
        {
            root = root,
            items = roots,
            top_items = roots,
            by_uri = by_uri,
            all_by_uri = all_by_uri,
            rows = rows,
            lines = lines,
            counts = counts,
            now = now,
        }
end

local function decorate_rows(buf, snapshot)
    ensure_hl()
    api.nvim_buf_clear_namespace(buf, SIGN_NS, 0, -1)
    if not snapshot then return end
    local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
    local fork_rows = {}
    local pending = fork_pending[buf]
    if pending then
        local function line_title(rest)
            local text = vim.trim(rest or "")
            local idx = text:find(SEP, 1, true)
            if idx then text = vim.trim(text:sub(1, idx - 1)) end
            return words(text)
        end
        local grouped = {}
        for row, line in ipairs(lines) do
            if not line:match "^%s*$" and not line:match "^%s+%S" then
                local uri, rest = line:match "^(acp://%S+)%s*(.*)$"
                if uri then
                    local group = grouped[uri] or {}
                    group[#group + 1] = { row = row, title = line_title(rest) }
                    grouped[uri] = group
                end
            end
        end
        for _, fork in ipairs(pending.forks or {}) do
            local group = grouped[fork.uri]
            local row
            if group then
                for _, entry in ipairs(group) do
                    if entry.title == fork.title or entry.row == fork.row then
                        row = entry.row
                        break
                    end
                end
                if not row then
                    local item = snapshot.by_uri and snapshot.by_uri[fork.uri] or nil
                    local rendered = item and item.rendered_title or ""
                    local differing = {}
                    for _, entry in ipairs(group) do
                        if entry.title ~= rendered then differing[#differing + 1] = entry end
                    end
                    row = (#differing == 1 and differing[1].row) or (group[2] and group[2].row)
                end
            end
            if row then fork_rows[row] = true end
        end
    end
    if next(fork_rows) ~= nil then winbar().ensure_mode_hl() end
    for row, line in ipairs(lines) do
        local indent, uri = line:match "^(%s*)(acp://%S+)"
        local item = uri and snapshot.all_by_uri and snapshot.all_by_uri[uri]
        if item then
            local spec = SIGNS[item.sign] or SIGNS.idle
            api.nvim_buf_set_extmark(buf, SIGN_NS, row - 1, 0, {
                sign_text = spec.text,
                sign_hl_group = spec.hl,
                priority = 10,
            })
            local start_col = #indent
            local end_col = start_col + #uri
            if end_col <= #line then
                api.nvim_buf_set_extmark(buf, SIGN_NS, row - 1, start_col, {
                    end_col = end_col,
                    hl_group = "CoterieInboxUri",
                    priority = 10,
                })
            end
            local age = age_label(item.updated, snapshot.now)
            if age then
                -- EOL virtual text sits right of the title on the same
                -- screen line and truncates at the window edge instead
                -- of wrapping when there is no room for it.
                api.nvim_buf_set_extmark(buf, SIGN_NS, row - 1, 0, {
                    virt_text = { { age, "CoterieInboxMeta" } },
                    virt_text_pos = "eol",
                    priority = 10,
                })
            end
            if fork_rows[row] then
                api.nvim_buf_set_extmark(buf, SIGN_NS, row - 1, 0, {
                    virt_text = { { " [Forking]", "AcpWinbarMode" } },
                    virt_text_pos = "eol",
                    priority = 11,
                })
            end
        end
    end
    local ok_parse, _, _, _, drafts = pcall(parse, lines, snapshot, true)
    if ok_parse and type(drafts) == "table" then
        local pending_creates = creating[buf]
        for _, draft in ipairs(drafts) do
            local text, hl
            if pending_creates and pending_creates.rows and pending_creates.rows[draft.row] then
                text, hl = "  [Starting]", "AcpWinbarMode"
            elseif draft.resolve_error then
                text, hl = "  ! " .. draft.resolve_error, "CoterieInboxDraftError"
            elseif draft.spec then
                text, hl = "  -> " .. spec_label(draft.spec) .. "  [draft]", "CoterieInboxDraftMeta"
            end
            if text then
                api.nvim_buf_set_extmark(buf, SIGN_NS, draft.row - 1, 0, {
                    virt_text = { { text, hl } },
                    virt_text_pos = "eol",
                    priority = 11,
                })
            end
        end
    end
end

local function prune_orphan_children(buf)
    local snapshot = snapshots[buf]
    if not snapshot or not snapshot.all_by_uri then return false end
    local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
    local root_present, any_present = {}, {}
    for _, line in ipairs(lines) do
        local indent, uri = line:match "^(%s*)(acp://%S+)"
        if uri then
            any_present[uri] = true
            if indent == "" then root_present[uri] = true end
        end
    end
    local remove = {}
    local any = false
    for row, line in ipairs(lines) do
        local indent, uri = line:match "^(%s+)(acp://%S+)"
        if indent and uri then
            local item = snapshot.all_by_uri[uri]
            if item then
                local root = item
                while root.parent do
                    root = root.parent
                end
                local orphan = root.uri ~= nil and not root_present[root.uri]
                if not orphan then
                    local parent = item.parent
                    while parent do
                        if parent.uri and not any_present[parent.uri] then
                            orphan = true
                            break
                        end
                        parent = parent.parent
                    end
                end
                if orphan then
                    remove[row] = true
                    any = true
                end
            end
        end
    end
    if not any then return false end

    local positions = {}
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        if api.nvim_win_is_valid(win) then
            local pos = api.nvim_win_get_cursor(win)
            positions[win] = { row = pos[1], col = pos[2] }
        end
    end
    local row_map, kept = {}, 0
    for row = 1, #lines do
        if not remove[row] then
            kept = kept + 1
            row_map[row] = kept
        end
    end
    for row = #lines, 1, -1 do
        if remove[row] then
            pcall(function() vim.cmd "undojoin" end)
            api.nvim_buf_set_lines(buf, row - 1, row, false, {})
        end
    end
    local function map_row(row)
        if row_map[row] then return row_map[row] end
        for next_row = row + 1, #lines do
            if row_map[next_row] then return row_map[next_row] end
        end
        for prev_row = row - 1, 1, -1 do
            if row_map[prev_row] then return row_map[prev_row] end
        end
        return 1
    end
    local new_lines = api.nvim_buf_get_lines(buf, 0, -1, false)
    for win, pos in pairs(positions) do
        if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
            local row = map_row(pos.row)
            local text = new_lines[row] or ""
            pcall(api.nvim_win_set_cursor, win, { row, math.min(pos.col, #text) })
        end
    end
    decorate_rows(buf, snapshot)
    return true
end

local function schedule_prune(buf)
    if prune_pending[buf] then return end
    prune_pending[buf] = true
    vim.schedule(function()
        prune_pending[buf] = nil
        if not api.nvim_buf_is_valid(buf) or not snapshots[buf] then return end
        if vim.fn.mode():match "^[iR]" then return end
        prune_orphan_children(buf)
    end)
end

local function update_winbar(buf)
    local snapshot = snapshots[buf]
    if not snapshot or not snapshot.counts then return end
    local counts = {}
    local function add(n, label)
        if n and n > 0 then counts[#counts + 1] = { text = ("%d %s"):format(n, label), group = "AcpWinbarQueue" } end
    end
    add(snapshot.counts.needs, "need feedback")
    add(snapshot.counts.failed, "failed")
    add(snapshot.counts.working, "working")
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        if api.nvim_win_is_valid(win) then
            vim.wo[win].winbar = winbar().render {
                harness = "coterie",
                counts = counts,
                width = api.nvim_win_get_width(win),
            }
        end
    end
end

local function line_indent(text)
    if text == nil or text == "" then return -1 end
    local ws = text:match "^%s*" or ""
    return #ws
end

local function folded_section_name(line)
    local header = line:match "^#%s+(.-)%s*$"
    if not header then return nil end
    local name = vim.trim(header):lower()
    if name == "settled" then return name end
end

function M._foldexpr(lnum)
    local line = vim.fn.getline(lnum)
    local section = folded_section_name(line)
    if section then return ">1" end
    if line:match "^#%s+" then return "0" end
    local folded = false
    for row = lnum - 1, 1, -1 do
        local prev = vim.fn.getline(row)
        local header = prev:match "^#%s+(.-)%s*$"
        if header then
            local name = vim.trim(header):lower()
            folded = name == "settled"
            break
        end
    end
    if line:match "^%s*$" then return folded and "1" or "0" end
    local indent = #(line:match "^%s*" or "")
    local base = folded and 1 or 0
    local level = base + math.floor(indent / #INDENT)
    local next_line = vim.fn.getline(lnum + 1)
    local next_indent = line_indent(next_line)
    if next_indent > indent and not next_line:match "^#%s+" then return ">" .. tostring(level + 1) end
    if level == 0 then return "0" end
    return tostring(level)
end

function M._foldtext()
    local first = vim.fn.getline(vim.v.foldstart)
    local header = first:match "^#%s+(.-)%s*$"
    local name = header and vim.trim(header):lower() or nil
    if name == "settled" then
        local count = 0
        for row = vim.v.foldstart + 1, vim.v.foldend do
            if vim.fn.getline(row):match "^acp://%S+" then count = count + 1 end
        end
        return ("+-- %d %s"):format(count, name)
    end
    local hidden = vim.v.foldend - vim.v.foldstart
    return first .. ("  (+%d lines)"):format(hidden)
end

local FOLDEXPR = "v:lua.require'acp.inbox'._foldexpr(v:lnum)"

local function folded_headers(buf)
    local out = {}
    local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
    for i, line in ipairs(lines) do
        if folded_section_name(line) then out[#out + 1] = i end
    end
    return out
end

local function setup_window(win, close_sections)
    if not api.nvim_win_is_valid(win) then return end
    local buf = api.nvim_win_get_buf(win)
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
        vim.wo[0][0].winfixheight = true
        if fresh or close_sections then
            vim.wo[0][0].foldlevel = 99
            vim.cmd "silent! normal! zx"
            for _, header in ipairs(folded_headers(buf)) do
                if header < vim.fn.line "$" then vim.cmd(("silent! %dfoldclose"):format(header)) end
            end
        end
    end)
    update_winbar(buf)
end

local function snapshot_has_fold_header(snapshot, name)
    if not snapshot or type(snapshot.lines) ~= "table" then return false end
    for _, line in ipairs(snapshot.lines) do
        if folded_section_name(line) == name then return true end
    end
    return false
end

local function capture_views(buf, previous_snapshot)
    local views = {}
    local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
    local headers = {}
    for i, line in ipairs(lines) do
        local name = folded_section_name(line)
        if name then headers[name] = i end
    end
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        if api.nvim_win_is_valid(win) then
            api.nvim_win_call(win, function()
                local pos = api.nvim_win_get_cursor(win)
                local line = api.nvim_buf_get_lines(buf, pos[1] - 1, pos[1], false)[1] or ""
                local folded_open = {}
                for name, row in pairs(headers) do
                    folded_open[name] = snapshot_has_fold_header(previous_snapshot, name)
                        and vim.fn.foldclosed(row) == -1
                end
                local closed_uris = {}
                local row = 1
                while row <= #lines do
                    local start = vim.fn.foldclosed(row)
                    if start ~= -1 then
                        local start_line = lines[start] or ""
                        if not folded_section_name(start_line) then
                            local uri = start_line:match "^%s*(acp://%S+)"
                            if uri then closed_uris[uri] = true end
                        end
                        local finish = vim.fn.foldclosedend(start)
                        row = math.max(row + 1, (finish or start) + 1)
                    else
                        row = row + 1
                    end
                end
                views[win] = {
                    row = pos[1],
                    col = pos[2],
                    uri = line:match "^%s*(acp://%S+)",
                    folded_open = folded_open,
                    closed_uris = closed_uris,
                }
            end)
        end
    end
    return views
end

local function restore_views(buf, views, lines, force_close)
    local headers = {}
    local uri_row = {}
    for i, line in ipairs(lines) do
        local name = folded_section_name(line)
        if name then headers[name] = i end
        local uri = line:match "^%s*(acp://%S+)"
        if uri then uri_row[uri] = i end
    end
    local max_row = math.max(1, #lines)
    for win, view in pairs(views) do
        if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
            api.nvim_win_call(win, function()
                vim.cmd "silent! normal! zx"
                local close_rows = {}
                for uri in pairs(view.closed_uris or {}) do
                    local row = uri_row[uri]
                    if row then close_rows[#close_rows + 1] = row end
                end
                table.sort(close_rows, function(a, b) return a > b end)
                for _, row in ipairs(close_rows) do
                    local fold = M._foldexpr(row)
                    if type(fold) == "string" and fold:sub(1, 1) == ">" then
                        vim.cmd(("silent! %dfoldclose"):format(row))
                    end
                end
                for name, row in pairs(headers) do
                    if row and row < vim.fn.line "$" then
                        local open = not force_close and view.folded_open and view.folded_open[name]
                        if open then
                            vim.cmd(("silent! %dfoldopen"):format(row))
                        else
                            vim.cmd(("silent! %dfoldclose"):format(row))
                        end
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
    local old_snapshot = snapshots[buf]
    local lines, snapshot = build(root)
    snapshots[buf] = snapshot

    local current = api.nvim_buf_get_lines(buf, 0, -1, false)
    local lines_changed = not vim.deep_equal(lines, current)
    local p = hover_preview
    if p and p.source_buf == buf then
        local new_item = snapshot.all_by_uri and p.uri and snapshot.all_by_uri[p.uri]
        if
            lines_changed
            or not new_item
            or new_item.preview ~= p.preview
            or new_item.rendered_title ~= p.title
            or hover_meta(new_item) ~= p.meta
        then
            close_hover_preview()
        end
    end
    if not lines_changed then
        decorate_rows(buf, snapshot)
        vim.bo[buf].modified = false
        update_winbar(buf)
        return
    end

    local views = capture_views(buf, old_snapshot)
    local levels = vim.bo[buf].undolevels
    if opts.initial then
        vim.bo[buf].undolevels = -1
    elseif opts.keep_undo then
        api.nvim_buf_call(buf, function() pcall(vim.cmd.undojoin) end)
    end
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    if opts.initial then vim.bo[buf].undolevels = levels end
    decorate_rows(buf, snapshot)
    vim.bo[buf].modified = false
    update_winbar(buf)
    restore_views(buf, views, lines, opts.initial)
end

local function split_title_rest(rest)
    local idx = rest:find(SEP, 1, true)
    if not idx then return vim.trim(rest), "" end
    return vim.trim(rest:sub(1, idx - 1)), rest:sub(idx + #SEP)
end

local function strip_indent(line)
    local ws, body = line:match "^(%s*)(.*)$"
    local width = 0
    for ch in ws:gmatch "." do
        width = width + (ch == "\t" and #INDENT or 1)
    end
    return width, body
end

local function override_token(tok)
    if type(tok) ~= "string" then return nil end
    if tok:sub(1, 1) == "@" then tok = tok:sub(2) end
    local key, value = tok:match "^([hme]):(.+)$"
    return key, value
end

local function parse_draft_line(line)
    local indent, body = strip_indent(line)
    if body == "" then return nil end
    if body:match "^\\@?[hme]:" then return { indent = indent, overrides = {}, title = words(body:sub(2)) } end
    local overrides, rest = {}, body
    while true do
        local tok, after = rest:match "^(%S+)%s*(.*)$"
        if not tok then break end
        local key, value = override_token(tok)
        if not key then break end
        overrides[key] = value
        rest = after
    end
    return { indent = indent, overrides = overrides, title = words(rest) }
end

local function item_config(item)
    if type(item) ~= "table" then return nil end
    local info = type(item.info) == "table" and item.info or nil
    local record = type(item.record) == "table" and item.record or nil
    local harness = item.harness or (info and info.harness) or (record and record.harness)
    if type(harness) ~= "string" or harness == "" then return nil end
    local model = item.model or (info and info.model) or (record and record.model)
    local effort = item.effort or (info and info.effort) or (record and record.effort)
    return { harness = harness, model = model, effort = effort }
end

local function latest_specs()
    local best = { harness = {}, model = {} }
    local function consider(cfg, updated)
        if not cfg or type(cfg.harness) ~= "string" or cfg.harness == "" then return end
        local t = tonumber(updated) or 0
        if not best.all or t > best.all.t then best.all = { cfg = cfg, t = t } end
        local h = best.harness[cfg.harness]
        if not h or t > h.t then best.harness[cfg.harness] = { cfg = cfg, t = t } end
        if type(cfg.model) == "string" and cfg.model ~= "" then
            local mk = cfg.harness .. "\0" .. cfg.model
            local m = best.model[mk]
            if not m or t > m.t then best.model[mk] = { cfg = cfg, t = t } end
        end
    end
    for _, session in ipairs(registry().all_sessions()) do
        local ok, info = pcall(session.info)
        if
            ok
            and type(info) == "table"
            and info.harness
            and not info.draft
            and not info.read_only
            and not info.parent_token
            and not info.parent_address
        then
            consider(
                { harness = info.harness, model = info.model, effort = info.effort },
                info.updated_at or info.started_at or 0
            )
        end
    end
    for _, record in ipairs(history.list()) do
        if record.harness and not record.parentAddress then
            consider({ harness = record.harness, model = record.model, effort = record.effort }, record.updatedAt or 0)
        end
    end
    return best
end

local function resolve_spec(overrides, parent_cfg, root_cfg, latest)
    local data = latest or latest_specs()
    local harness = overrides.h or (parent_cfg and parent_cfg.harness) or (root_cfg and root_cfg.harness)
    if type(harness) ~= "string" or harness == "" then return nil, "no harness (add h:<harness>)" end
    if not config.harness_command(harness) then return nil, "unknown harness: " .. tostring(harness) end
    local model
    if overrides.m then
        model = overrides.m
    elseif parent_cfg and parent_cfg.harness == harness and parent_cfg.model then
        model = parent_cfg.model
    elseif root_cfg and root_cfg.harness == harness and root_cfg.model then
        model = root_cfg.model
    else
        local h = data.harness[harness]
        model = h and h.cfg.model or nil
    end
    local effort
    if overrides.e then
        effort = overrides.e
    elseif parent_cfg and parent_cfg.harness == harness and parent_cfg.model == model and parent_cfg.effort then
        effort = parent_cfg.effort
    elseif
        not parent_cfg
        and root_cfg
        and root_cfg.harness == harness
        and root_cfg.model == model
        and root_cfg.effort
    then
        effort = root_cfg.effort
    elseif type(model) == "string" and model ~= "" then
        local m = data.model[harness .. "\0" .. model]
        effort = m and m.cfg.effort or nil
    end
    return { harness = harness, model = model, effort = effort }
end

function spec_label(spec)
    if not spec then return "?" end
    local parts = {
        spec.harness or "?",
        spec.model or "default",
        spec.effort or "default",
    }
    return table.concat(parts, SEP)
end

function parse(lines, snapshot, lenient)
    local entries, grouped, drafts = {}, {}, {}
    local child_entries, child_rows = {}, {}
    local section = "active"
    local stack = {}
    local latest = latest_specs()
    local root_spec = latest.all and latest.all.cfg or nil
    local first_error

    local function push_stack(entry)
        while #stack > 0 and stack[#stack].indent >= entry.indent do
            table.remove(stack)
        end
        entry.parent = stack[#stack]
        stack[#stack + 1] = entry
        return entry.parent
    end

    for row, line in ipairs(lines) do
        local header = line:match "^#%s+(.-)%s*$"
        if header then
            local h = vim.trim(header):lower()
            if h:match "^settled" then
                section = "settled"
            else
                section = "active"
            end
        elseif not line:match "^%s*$" then
            local indent, body = strip_indent(line)
            local uri, rest = body:match "^(acp://%S+)%s*(.*)$"
            if uri and indent == 0 then
                local item = snapshot and snapshot.by_uri and snapshot.by_uri[uri] or nil
                if not item then
                    if not lenient then
                        if snapshot and snapshot.all_by_uri and snapshot.all_by_uri[uri] then
                            first_error = first_error
                                or ("line %d is a worker thread; fork its parent instead"):format(row)
                        else
                            first_error = first_error or ("line %d is not a known thread"):format(row)
                        end
                    end
                else
                    local entry = {
                        kind = "thread",
                        row = row,
                        indent = indent,
                        uri = uri,
                        item = item,
                        spec = item_config(item),
                    }
                    push_stack(entry)
                    local group = grouped[uri] or {}
                    if #group >= 2 then
                        if not lenient then first_error = first_error or ("line %d duplicates %s"):format(row, uri) end
                    else
                        group[#group + 1] = {
                            row = row,
                            uri = uri,
                            item = item,
                            section = section,
                            title = words(split_title_rest(rest)),
                        }
                        grouped[uri] = group
                        entries[#entries + 1] = group[#group]
                    end
                end
            elseif uri then
                local item = snapshot and snapshot.all_by_uri and snapshot.all_by_uri[uri] or nil
                if item then
                    local is_root_item = snapshot.by_uri and snapshot.by_uri[uri] == item
                    local entry = {
                        kind = "thread",
                        row = row,
                        indent = indent,
                        uri = uri,
                        item = item,
                        spec = item_config(item),
                    }
                    push_stack(entry)
                    if not is_root_item then
                        if child_rows[uri] then
                            if not lenient then
                                first_error = first_error or ("line %d duplicates %s"):format(row, uri)
                            end
                        else
                            local child_entry = {
                                row = row,
                                uri = uri,
                                item = item,
                                section = section,
                                title = words(split_title_rest(rest)),
                            }
                            child_rows[uri] = child_entry
                            child_entries[#child_entries + 1] = child_entry
                        end
                    end
                end
            else
                local draft = parse_draft_line(line)
                if draft then
                    draft.kind = "draft"
                    draft.row = row
                    draft.section = section
                    local parent = push_stack(draft)
                    local parent_cfg = parent and parent.spec
                    draft.spec, draft.resolve_error = resolve_spec(draft.overrides, parent_cfg, root_spec, latest)
                    drafts[#drafts + 1] = draft
                end
            end
        end
    end

    if first_error and not lenient then return nil, first_error end

    local seen, active_order, forks, originals = {}, {}, {}, {}
    for uri, group in pairs(grouped) do
        local orig = group[1]
        local fork_entry
        if #group == 2 then
            local rendered = group[1].item.rendered_title or ""
            local differing = {}
            for _, entry in ipairs(group) do
                if entry.title ~= rendered then differing[#differing + 1] = entry end
            end
            if #differing == 1 then
                fork_entry = differing[1]
                orig = group[1] == fork_entry and group[2] or group[1]
            else
                fork_entry = group[2]
            end
            local base = rendered ~= "" and rendered or "(untitled)"
            local fork_title = fork_entry.title
            if fork_title == "" or fork_title == "(untitled)" or fork_title == rendered then
                fork_title = base .. " (copy)"
            end
            forks[#forks + 1] = { item = group[1].item, uri = uri, title = fork_title, row = fork_entry.row }
        end
        originals[uri] = orig
    end
    table.sort(forks, function(a, b) return a.row < b.row end)

    for _, entry in ipairs(entries) do
        if originals[entry.uri] == entry then
            seen[entry.uri] = {
                settled = entry.section == "settled",
                title = entry.title,
            }
            if entry.section == "active" then active_order[#active_order + 1] = entry.item.key end
        end
    end
    for _, entry in ipairs(child_entries) do
        seen[entry.uri] = {
            settled = entry.section == "settled",
            title = entry.title,
        }
    end
    for _, fork in ipairs(forks) do
        for _, entry in ipairs(entries) do
            if entry.section == "active" and originals[entry.uri] == entry then
                if entry.row < fork.row then
                    fork.prev_key = entry.item.key
                elseif entry.row > fork.row and not fork.next_key then
                    fork.next_key = entry.item.key
                end
            end
        end
    end
    return seen, active_order, forks, drafts
end

local function fork_block_reason(item)
    local sid = item.session_id or (item.record and item.record.sessionId)
    if type(sid) ~= "string" or sid == "" then return "the thread has no session ID yet" end
    if item.session then
        local ok, info = pcall(item.session.info)
        if ok and type(info) == "table" then
            if info.busy or info.status == "busy" or info.status == "starting" or info.status == "loading" then
                return "wait for the thread to finish before forking it"
            end
            local ok_status, status = pcall(agents.status, info)
            if ok_status and (status == "working" or status == "question") then
                return "wait for the thread to finish before forking it"
            end
        end
    elseif item.status == "working" or item.status == "question" then
        return "wait for the thread to finish before forking it"
    end
    return nil
end

local function descendants(item, out, seen)
    out = out or {}
    seen = seen or {}
    for _, child in ipairs(item.children or {}) do
        if not seen[child] then
            seen[child] = true
            out[#out + 1] = child
            descendants(child, out, seen)
        end
    end
    return out
end

local function close_settled_item(item, closing)
    closing = closing or {}
    if closing[item] then return end
    closing[item] = true
    for _, child in ipairs(item.children or {}) do
        close_settled_item(child, closing)
    end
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

local function item_title(item)
    local title = item.rendered_title
    if type(title) == "string" and title ~= "" then return title end
    local mark = get_mark(load_store(), item.aliases or {}, item.raw_ids or {})
    title = words((mark and mark.title) or item.auto_title or "")
    if title == "" then title = item.uri or "session" end
    return title
end

local function find_session_item(list, session)
    for _, item in ipairs(list or {}) do
        if item.session == session then return item end
        local found = find_session_item(item.children, session)
        if found then return found end
    end
end

local function build_session_item(session, info)
    local uri = agents.buffer_name(info)
    local record
    for _, entry in ipairs(history.list()) do
        if
            (info.token and entry.id == info.token)
            or (info.session_id and entry.sessionId == info.session_id and (not info.harness or entry.harness == info.harness))
            or (uri and entry.buffer == uri)
        then
            record = entry
            break
        end
    end
    return {
        key = canonical_key(info.token, info.harness, info.session_id) or (uri and ("uri:" .. uri) or nil),
        id = info.token,
        session_id = info.session_id,
        harness = info.harness,
        name = info.name,
        uri = uri,
        auto_title = words(info.title or info.name or info.description or (record and record.title) or ""),
        status = sign_kind(agents.status(info)),
        live = true,
        updated = info.updated_at or (record and record.updatedAt) or os.time(),
        session = session,
        record = record,
        aliases = item_aliases(info.token, info.harness, info.session_id, record),
        raw_ids = legacy_ids(info.session_id, record),
    }
end

local function settle_item(item)
    if type(item) ~= "table" then
        vim.notify("Coterie: no session to settle", vim.log.levels.WARN)
        return false
    end
    local current_status = item.status or "idle"
    if item.session then
        local ok, live = pcall(item.session.info)
        if ok and type(live) == "table" then current_status = sign_kind(agents.status(live)) end
    end
    local existing = get_mark(load_store(true), item.aliases or {}, item.raw_ids or {}) or {}
    if current_status == "question" and existing.settled ~= true and item.settled ~= true then
        vim.notify(
            ("Coterie: kept %q active - answer or decline its question first."):format(item_title(item)),
            vim.log.levels.INFO
        )
        return false
    end
    local aliases = type(item.aliases) == "table" and item.aliases or {}
    local raw_ids = type(item.raw_ids) == "table" and item.raw_ids or {}
    local key = item.key or aliases[1]
    close_settled_item(item)
    update_store(function(store)
        if key then
            set_mark(store, key, aliases, raw_ids, {
                settled = true,
                done = nil,
                failed = current_status == "failed" or nil,
                status = existing.status,
                title = existing.title,
            })
        end
        for _, child in ipairs(descendants(item)) do
            local child_aliases = type(child.aliases) == "table" and child.aliases or {}
            local child_raw_ids = type(child.raw_ids) == "table" and child.raw_ids or {}
            local child_key = child.key or child_aliases[1]
            if child_key then
                local child_mark = get_mark(store, child_aliases, child_raw_ids)
                if not child_mark or child_mark.settled ~= true then
                    set_mark(store, child_key, child_aliases, child_raw_ids, {
                        settled = true,
                        title = child_mark and child_mark.title or nil,
                    })
                end
            end
        end
        if type(store.order) == "table" then
            local keys = {}
            if key then keys[key] = true end
            for _, alias in ipairs(aliases) do
                keys[alias] = true
            end
            for root, list in pairs(store.order) do
                if type(list) == "table" then
                    local kept = {}
                    for _, entry in ipairs(list) do
                        if not keys[entry] then kept[#kept + 1] = entry end
                    end
                    store.order[root] = #kept > 0 and kept or nil
                end
            end
        end
        return true
    end)
    schedule_refresh()
    return true
end

---Settle the current session, or the item under the cursor in the inbox.
---@param ref? { session?: table, buffer?: integer }
---@return boolean
function M.settle(ref)
    local session, info
    if type(ref) == "table" then
        session = ref.session
        if not session and ref.buffer then
            for _, candidate in ipairs(registry().all_sessions()) do
                if candidate.buffer() == ref.buffer then
                    session = candidate
                    break
                end
            end
        end
        if session then
            local ok, live = pcall(session.info)
            if ok and type(live) == "table" then info = live end
        end
    else
        local buf = api.nvim_get_current_buf()
        if api.nvim_buf_get_name(buf) == M.name then
            local item = item_at_cursor(buf)
            if not item then
                vim.notify("Coterie: no session under the cursor", vim.log.levels.WARN)
                return false
            end
            return settle_item(item)
        end
        for _, candidate in ipairs(registry().all_sessions()) do
            if candidate.buffer() == buf then
                session = candidate
                break
            end
        end
        if session then
            local ok, live = pcall(session.info)
            if ok and type(live) == "table" then info = live end
        end
    end
    if not info then
        vim.notify("Coterie: no session in the current buffer", vim.log.levels.WARN)
        return false
    end
    local root = project_root(info.root or info.cwd) or project_root(vim.fn.getcwd())
    local item = find_session_item(collect_threads(root), session) or build_session_item(session, info)
    return settle_item(item)
end

local function create_drafts(buf, plans, snapshot, title_changed, notify_kept)
    local state = {
        rows = {},
        plans = plans,
        pending = #plans,
        sessions = {},
        aborted = false,
        finished = false,
    }
    for _, plan in ipairs(plans) do
        state.rows[plan.draft.row] = true
    end
    creating[buf] = state

    local function parent_key_for(plan)
        if plan.parent_plan then return plan.parent_plan.key end
        local parent = plan.draft.parent
        if parent and parent.kind == "thread" then return parent.item.key end
    end

    local function finish()
        if state.finished then return end
        state.finished = true
        if state.aborted then
            for _, entry in ipairs(state.sessions) do
                pcall(entry.session.close)
            end
            creating[buf] = nil
            if api.nvim_buf_is_valid(buf) then
                vim.bo[buf].modified = true
                if snapshots[buf] then decorate_rows(buf, snapshots[buf]) end
            end
            vim.notify("Coterie: could not start " .. tostring(state.failed), vim.log.levels.ERROR)
            return
        end
        update_store(function(store)
            store.parents = type(store.parents) == "table" and store.parents or {}
            for _, plan in ipairs(plans) do
                local info = plan.info or {}
                local token = info.token or plan.token
                local spec = plan.spec
                local session_id = info.session_id
                local key = canonical_key(token, spec.harness, session_id) or plan.key
                local aliases = item_aliases(token, spec.harness, session_id)
                local raw_ids = legacy_ids(session_id)
                set_mark(store, key, aliases, raw_ids, { title = plan.title ~= "" and plan.title or nil })
                local parent_key = parent_key_for(plan)
                if parent_key then
                    store.parents[key] = parent_key
                else
                    store.parents[key] = nil
                end
            end
            return true
        end)
        creating[buf] = nil
        if not api.nvim_buf_is_valid(buf) then return end
        render(buf, { keep_undo = true })
        if title_changed then events.emit "inbox_titles_changed" end
        if notify_kept then notify_kept() end
    end

    local function fail(plan, message)
        if state.aborted then return end
        state.aborted = true
        state.failed = ("line %d: %s"):format(plan.draft.row, tostring(message or "could not start session"))
        finish()
    end

    for _, plan in ipairs(plans) do
        if state.aborted then break end
        local spec = plan.spec
        local session_var
        local session, err = registry().start_thread {
            harness = spec.harness,
            cmd = config.harness_command(spec.harness),
            cwd = snapshot.root,
            model = spec.model,
            effort = spec.effort,
            title = plan.title ~= "" and plan.title or "(untitled)",
            show = false,
            focus = false,
            strict_config = true,
            on_ready = function()
                if state.aborted or state.finished then
                    if session_var then pcall(session_var.close) end
                    return
                end
                session_var = session_var or plan.session
                pcall(session_var.render)
                local ok, info = pcall(session_var.info)
                plan.info = ok and type(info) == "table" and info or nil
                plan.token = plan.info and plan.info.token or plan.token
                state.pending = state.pending - 1
                if state.pending == 0 then finish() end
            end,
            on_error = function(message) fail(plan, message) end,
        }
        if state.aborted then
            if session then pcall(session.close) end
            break
        end
        if not session then
            fail(plan, err)
            break
        end
        session_var = session
        plan.session = session
        local ok, info = pcall(session.info)
        plan.token = ok and type(info) == "table" and info.token or nil
        plan.key = plan.token and ("id:" .. plan.token) or nil
        state.sessions[#state.sessions + 1] = { session = session, plan = plan }
    end
    if not state.aborted and not state.finished then
        if api.nvim_buf_is_valid(buf) then
            vim.bo[buf].modified = false
            if snapshots[buf] then decorate_rows(buf, snapshots[buf]) end
        end
    end
end

local function write(buf)
    local snapshot = snapshots[buf]
    if not snapshot then return end
    if creating[buf] then
        vim.notify("Coterie: sessions are still starting; wait before writing the inbox again", vim.log.levels.WARN)
        return
    end
    if fork_pending[buf] then
        vim.notify(
            "Coterie: fork in progress; wait for it to finish before writing the inbox again",
            vim.log.levels.WARN
        )
        return
    end
    local seen, active_order, forks, drafts = parse(api.nvim_buf_get_lines(buf, 0, -1, false), snapshot)
    if not seen then return vim.notify("Coterie: " .. tostring(active_order), vim.log.levels.ERROR) end
    for _, draft in ipairs(drafts or {}) do
        if draft.resolve_error then
            return vim.notify(("Coterie: line %d: %s"):format(draft.row, draft.resolve_error), vim.log.levels.ERROR)
        end
    end
    if #(drafts or {}) > 0 and #(forks or {}) > 0 then
        return vim.notify("Coterie: create and fork in separate writes", vim.log.levels.ERROR)
    end
    local plans = {}
    local plan_by_draft = {}
    for _, draft in ipairs(drafts or {}) do
        local parent_plan = draft.parent and draft.parent.kind == "draft" and plan_by_draft[draft.parent] or nil
        local plan = {
            draft = draft,
            spec = draft.spec,
            title = draft.title,
            parent_plan = parent_plan,
        }
        plan_by_draft[draft] = plan
        plans[#plans + 1] = plan
    end
    for _, fork in ipairs(forks or {}) do
        local reason = fork_block_reason(fork.item)
        if reason then
            return vim.notify(("Coterie: could not fork %q: %s"):format(fork.title, reason), vim.log.levels.ERROR)
        end
    end

    local kept_question = {}
    local forgotten = {}
    local to_close = {}
    local queued_close = {}
    local function queue_close(item)
        if queued_close[item] then return end
        queued_close[item] = true
        to_close[#to_close + 1] = item
    end
    local title_changed = false
    update_store(function(store)
        local function process(item, parent_settled)
            local line = seen[item.uri]
            local is_child = item.parent ~= nil
            -- Hidden children under an active parent (settled or inactive
            -- agent rows) have no lines in the buffer. Their absence is not
            -- a deletion and must not forget or settle them.
            if is_child and hidden_child(item) and not line and not parent_settled then return end
            local forget = not line and item.settled == true
            if forget then forgotten[#forgotten + 1] = item end
            local existing = get_mark(store, item.aliases, item.raw_ids)
            local next_mark = {
                settled = existing and existing.settled or nil,
                done = existing and existing.done or nil,
                failed = existing and existing.failed or nil,
                status = existing and existing.status or nil,
                title = existing and existing.title or nil,
            }
            local current_status = item.status
            if item.session then
                local ok, live_info = pcall(item.session.info)
                if ok and type(live_info) == "table" then current_status = sign_kind(agents.status(live_info)) end
            end
            local want_settled = not forget and ((not line) or line.settled)
            local kept_question_here = false
            if want_settled and current_status == "question" and not item.settled then
                local label = (line and line.title ~= "" and line.title) or item.rendered_title
                kept_question[#kept_question + 1] = label
                want_settled = false
                kept_question_here = true
            end
            local just_settled = want_settled and not item.settled
            if want_settled then
                if not item.settled then
                    next_mark.settled = true
                    next_mark.failed = current_status == "failed" or nil
                    queue_close(item)
                end
                next_mark.done = nil
                local kids = descendants(item)
                for _, child in ipairs(kids) do
                    local child_mark = get_mark(store, child.aliases, child.raw_ids)
                    if not child_mark or child_mark.settled ~= true then
                        set_mark(store, child.key, child.aliases, child.raw_ids, {
                            settled = true,
                            title = child_mark and child_mark.title or nil,
                        })
                    end
                    if child.session then queue_close(child) end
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
            if forget then
                local function clear_parent(target)
                    if type(store.parents) ~= "table" then return end
                    for _, alias in ipairs(target.aliases or {}) do
                        store.parents[alias] = nil
                    end
                end
                clear_parent(item)
                for _, child in ipairs(descendants(item)) do
                    set_mark(store, child.key, child.aliases, child.raw_ids, {})
                    clear_parent(child)
                end
            end
            set_mark(store, item.key, item.aliases, item.raw_ids, forget and {} or next_mark)
            if not forget and not just_settled and not kept_question_here then
                local child_parent_settled = next_mark.settled == true
                for _, child in ipairs(item.children or {}) do
                    process(child, child_parent_settled)
                end
            end
        end
        for _, item in ipairs(snapshot.top_items or {}) do
            process(item, false)
        end
        store.order[snapshot.root] = #active_order > 0 and active_order or nil
        return true
    end)

    for _, item in ipairs(to_close) do
        close_settled_item(item)
    end

    if #forgotten > 0 then
        local entries, segment_files = {}, {}
        local function collect_forget(item)
            if item.session_id then entries[#entries + 1] = { sessionId = item.session_id, harness = item.harness } end
            local record = item.record
            if record then
                if record.sessionId then
                    entries[#entries + 1] = { sessionId = record.sessionId, harness = record.harness }
                end
                for _, seg in ipairs(record.conversation and record.conversation.segments or {}) do
                    if type(seg) == "table" then
                        if seg.sessionId then
                            entries[#entries + 1] = { sessionId = seg.sessionId, harness = seg.harness }
                        end
                        if seg.snapshot then segment_files[#segment_files + 1] = seg.snapshot end
                    end
                end
            end
            for _, child in ipairs(item.children or {}) do
                collect_forget(child)
            end
        end
        for _, item in ipairs(forgotten) do
            collect_forget(item)
            close_settled_item(item)
        end
        history.forget(entries)
        for _, name in ipairs(segment_files) do
            conversation.delete_snapshot(name)
        end
        vim.notify(
            ("Coterie: forgot %d %s"):format(#forgotten, #forgotten == 1 and "thread" or "threads"),
            vim.log.levels.INFO
        )
    end

    local function notify_kept()
        if #kept_question == 1 then
            vim.notify(
                ("Coterie: kept %q active - answer or decline its question first."):format(kept_question[1]),
                vim.log.levels.INFO
            )
        elseif #kept_question > 1 then
            vim.notify(
                ("Coterie: kept %d threads active - answer or decline their questions first."):format(#kept_question),
                vim.log.levels.INFO
            )
        end
    end

    if #plans > 0 then
        create_drafts(buf, plans, snapshot, title_changed, notify_kept)
        return
    end

    if forks and #forks > 0 then
        fork_pending[buf] = { count = #forks, forks = forks }
        for _, fork in ipairs(forks) do
            registry().fork_session(fork.item, {
                title = fork.title,
                on_done = function(err, info)
                    vim.schedule(function()
                        if not api.nvim_buf_is_valid(buf) then
                            fork_pending[buf] = nil
                            return
                        end
                        local pending = fork_pending[buf]
                        local last = true
                        if pending and pending.forks then
                            for i, entry in ipairs(pending.forks) do
                                if entry == fork then
                                    table.remove(pending.forks, i)
                                    break
                                end
                            end
                            pending.count = math.max(0, (pending.count or 1) - 1)
                            last = pending.count == 0
                            if last then fork_pending[buf] = nil end
                        end
                        local new_uri
                        if err or not info then
                            vim.notify(
                                ("Coterie: could not fork %q: %s"):format(
                                    fork.title,
                                    tostring(err or "no session returned")
                                ),
                                vim.log.levels.ERROR
                            )
                        else
                            new_uri = agents.buffer_name(info)
                            local key = canonical_key(info.token, info.harness, info.session_id)
                                or (new_uri and ("uri:" .. new_uri) or nil)
                            if key then
                                local aliases = item_aliases(info.token, info.harness, info.session_id)
                                local raw_ids = legacy_ids(info.session_id)
                                update_store(function(store)
                                    set_mark(store, key, aliases, raw_ids, { title = fork.title })
                                    local order = type(store.order[snapshot.root]) == "table"
                                            and store.order[snapshot.root]
                                        or {}
                                    local function find(k)
                                        for i, v in ipairs(order) do
                                            if v == k then return i end
                                        end
                                    end
                                    local at
                                    if fork.prev_key then
                                        local i = find(fork.prev_key)
                                        if i then at = i + 1 end
                                    end
                                    if not at and fork.next_key then
                                        local i = find(fork.next_key)
                                        if i then at = i end
                                    end
                                    if at then
                                        table.insert(order, at, key)
                                    else
                                        order[#order + 1] = key
                                    end
                                    store.order[snapshot.root] = order
                                    return true
                                end)
                            end
                            events.emit "inbox_titles_changed"
                            vim.notify(
                                ("Coterie: forked %q%s"):format(fork.title, new_uri and (" as " .. new_uri) or ""),
                                vim.log.levels.INFO
                            )
                        end
                        if last then
                            render(buf, { keep_undo = true })
                            if new_uri then
                                for _, win in ipairs(vim.fn.win_findbuf(buf)) do
                                    if api.nvim_win_is_valid(win) then
                                        api.nvim_win_call(win, function()
                                            local buf_lines = api.nvim_buf_get_lines(buf, 0, -1, false)
                                            for i, line in ipairs(buf_lines) do
                                                if line:match "^%s*(acp://%S+)" == new_uri then
                                                    pcall(api.nvim_win_set_cursor, win, { i, 0 })
                                                    break
                                                end
                                            end
                                        end)
                                    end
                                end
                            end
                        end
                    end)
                end,
            })
        end
        if api.nvim_buf_is_valid(buf) and snapshots[buf] then decorate_rows(buf, snapshots[buf]) end
        notify_kept()
        return
    end

    render(buf, { keep_undo = true })
    if title_changed then events.emit "inbox_titles_changed" end
    notify_kept()
end

schedule_refresh = function()
    if refresh_pending or next(snapshots) == nil then return end
    refresh_pending = true
    vim.schedule(function()
        refresh_pending = false
        for buf in pairs(snapshots) do
            if not api.nvim_buf_is_valid(buf) then
                snapshots[buf] = nil
                fork_pending[buf] = nil
                creating[buf] = nil
            elseif not vim.bo[buf].modified and not fork_pending[buf] and not creating[buf] then
                render(buf)
            end
        end
    end)
end

local tracking_scheduled = false
local function track_live_states()
    local store = load_store()
    local changed = {}
    for _, session in ipairs(registry().all_sessions()) do
        local ok, info = pcall(session.info)
        if ok and type(info) == "table" then
            local uri = agents.buffer_name(info)
            if type(uri) == "string" and uri:match "^acp://%S+$" then
                local key = canonical_key(info.token, info.harness, info.session_id) or ("uri:" .. uri)
                local item = {
                    key = key,
                    live = true,
                    status = sign_kind(agents.status(info)),
                    replayed = info.replayed == true,
                    loading = info.conn == "loading"
                        or info.phase == "loading"
                        or info.status == "loading"
                        or info.status == "starting",
                    aliases = item_aliases(info.token, info.harness, info.session_id),
                    raw_ids = legacy_ids(info.session_id),
                    visible = info.buf ~= nil and api.nvim_get_current_buf() == info.buf,
                }
                local mark = get_mark(store, item.aliases, item.raw_ids) or {}
                local next_mark = advance_mark(mark, item)
                if mark_differs(mark, next_mark) then changed[#changed + 1] = { item = item, mark = next_mark } end
            end
        end
    end
    if #changed == 0 then return end
    update_store(function(fresh)
        for _, entry in ipairs(changed) do
            local item = entry.item
            set_mark(fresh, item.key, item.aliases, item.raw_ids, entry.mark)
        end
        return true
    end)
    schedule_refresh()
end

local function schedule_track()
    if tracking_scheduled then return end
    tracking_scheduled = true
    vim.schedule(function()
        tracking_scheduled = false
        pcall(track_live_states)
    end)
end

local function refs_for_uri(uri)
    if type(uri) ~= "string" or not uri:match "^acp://%S+$" then return nil end
    for _, session in ipairs(registry().all_sessions()) do
        local ok, info = pcall(session.info)
        if ok and type(info) == "table" and agents.buffer_name(info) == uri then
            return item_aliases(info.token, info.harness, info.session_id), legacy_ids(info.session_id)
        end
    end
    for _, record in ipairs(history.list()) do
        if registry().history_uri(record) == uri then
            return item_aliases(record.id, record.harness, record.sessionId, record),
                legacy_ids(record.sessionId, record)
        end
    end
    return nil
end

local function mark_seen(uri)
    local aliases, raw_ids = refs_for_uri(uri)
    if not aliases then return end
    local changed = false
    update_store(function(store)
        local mark = get_mark(store, aliases, raw_ids)
        if not mark or mark.done ~= true then return false end
        local key = aliases[1]
        set_mark(store, key, aliases, raw_ids, {
            settled = mark.settled,
            done = false,
            failed = mark.failed,
            title = mark.title,
            status = mark.status,
        })
        changed = true
        return true
    end)
    if changed then schedule_refresh() end
end

events.on("state_changed", schedule_refresh)
events.on("state_changed", schedule_track)

local seen_group = api.nvim_create_augroup("acp_inbox_seen", { clear = true })
api.nvim_create_autocmd("BufEnter", {
    group = seen_group,
    pattern = "acp://*",
    callback = function(ev) mark_seen(api.nvim_buf_get_name(ev.buf)) end,
})

local function choice_items(choices, kind)
    local out = {}
    for _, c in ipairs(choices or {}) do
        local value = tostring(c.value)
        local name = c.name and tostring(c.name) or value
        local abbr = name ~= value and (name .. "  " .. value) or value
        out[#out + 1] = {
            word = value,
            abbr = abbr,
            menu = kind,
            info = c.description and tostring(c.description) or value,
        }
    end
    return out
end

local function resolve_choice_value(choices, wanted)
    if type(wanted) ~= "string" or wanted == "" then return wanted end
    local lower = wanted:lower()
    for _, c in ipairs(choices or {}) do
        local value = tostring(c.value)
        local name = c.name and tostring(c.name) or nil
        if
            value == wanted
            or (name and name == wanted)
            or value:lower() == lower
            or (name and name:lower() == lower)
        then
            return value
        end
    end
    local entries = {}
    for _, c in ipairs(choices or {}) do
        entries[#entries + 1] = {
            c = c,
            text = tostring(c.name or c.value) .. " " .. tostring(c.value),
        }
    end
    local matched = vim.fn.matchfuzzy(entries, wanted, { key = "text" })
    return matched[1] and tostring(matched[1].c.value) or wanted
end

local function draft_parent_config(lines, snapshot, row)
    local _, _, _, drafts = parse(lines, snapshot, true)
    for _, d in ipairs(drafts or {}) do
        if d.row == row then
            local parent = d.parent
            if not parent then return nil end
            if parent.kind == "thread" then return item_config(parent.item) end
            return parent.spec
        end
    end
end

local function draft_completion(buf, line, col0, base_override)
    local snapshot = snapshots[buf]
    local _, body = strip_indent(line)
    if body == "" or body:match "^#" or body:match "^acp://" then return nil end
    if body:match "^\\@?[hme]:" then return nil end
    col0 = math.max(0, math.min(col0 or #line, #line))
    local start0 = col0
    while start0 > 0 and not line:sub(start0, start0):match "%s" do
        start0 = start0 - 1
    end
    if start0 >= col0 then return nil end
    local before = line:sub(start0 + 1, col0)
    local prefix = before:match "^(@?[hme]:)"
    if not prefix then return nil end
    local before_token = line:sub(1, start0)
    for word in before_token:gmatch "%S+" do
        if not override_token(word) then return nil end
    end
    local token_end = col0
    while token_end < #line and not line:sub(token_end + 1, token_end + 1):match "%s" do
        token_end = token_end + 1
    end
    local other = {}
    local pos = 1
    while true do
        while pos <= #line and line:sub(pos, pos):match "%s" do
            pos = pos + 1
        end
        if pos > #line then break end
        local ts = pos
        while pos <= #line and not line:sub(pos, pos):match "%s" do
            pos = pos + 1
        end
        local te = pos - 1
        local tok = line:sub(ts, te)
        local overlaps = (ts - 1) < token_end and te > start0
        if not overlaps then
            local k, v = override_token(tok)
            if not k then break end
            other[k] = v
        end
    end
    local latest = latest_specs()
    local root_cfg = latest.all and latest.all.cfg or nil
    local row = vim.fn.line "."
    local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
    local parent_cfg = draft_parent_config(lines, snapshot, row)
    local resolved = resolve_spec(other, parent_cfg, root_cfg, latest)
    local field = prefix:match "([hme]):"
    local items = {}
    if field == "h" then
        local raw = config.configured_harnesses()
        local installed, missing = {}, {}
        for _, harness in ipairs(raw) do
            local item = { value = harness.name, name = harness.name }
            if vim.fn.executable(harness.cmd[1]) == 1 then
                installed[#installed + 1] = item
            else
                missing[#missing + 1] = item
            end
        end
        for _, list in ipairs { installed, missing } do
            vim.list_extend(items, choice_items(list, "harness"))
        end
    elseif field == "m" then
        if not resolved then return nil end
        local choices = registry().harness_choices(resolved.harness).model
        if not choices then return nil end
        items = choice_items(choices, "model")
    elseif field == "e" then
        if not resolved then return nil end
        local all = registry().harness_choices(resolved.harness)
        local model = resolve_choice_value(all.model, resolved.model)
        if not model then return nil end
        local choices = registry().harness_choices(resolved.harness, model).effort
        if not choices then return nil end
        items = choice_items(choices, "effort")
    end
    local query = base_override or before:sub(#prefix + 1)
    if query ~= "" then
        local entries = {}
        for _, item in ipairs(items) do
            local copy = vim.deepcopy(item)
            copy.text = item.word .. " " .. tostring(item.abbr or "") .. " " .. tostring(item.menu or "")
            entries[#entries + 1] = copy
        end
        local matched = vim.fn.matchfuzzy(entries, query, { key = "text" })
        items = {}
        for _, item in ipairs(matched) do
            item.text = nil
            items[#items + 1] = item
        end
    end
    return start0 + #prefix, items
end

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

    api.nvim_buf_set_keymap(buf, "n", "<CR>", "", {
        silent = true,
        noremap = true,
        callback = function()
            local uri = api.nvim_get_current_line():match "^%s*(acp://%S+)"
            if not uri then
                api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "n", false)
                return
            end
            close_hover_preview()
            local thread_buf
            for _, b in ipairs(api.nvim_list_bufs()) do
                if api.nvim_buf_is_valid(b) and api.nvim_buf_get_name(b) == uri then
                    thread_buf = b
                    break
                end
            end
            if not thread_buf then return end
            local target
            for _, win in ipairs(vim.fn.win_findbuf(thread_buf)) do
                if api.nvim_win_is_valid(win) then
                    if api.nvim_win_get_tabpage(win) == api.nvim_get_current_tabpage() then
                        target = win
                        break
                    end
                    target = target or win
                end
            end
            if target then
                vim.fn.win_gotoid(target)
            else
                api.nvim_win_set_buf(0, thread_buf)
            end
        end,
    })

    api.nvim_buf_set_keymap(buf, "n", "K", "", {
        silent = true,
        noremap = true,
        callback = function() preview_under_cursor(buf) end,
        desc = "coterie: preview session",
    })

    vim.bo[buf].completefunc = function(findstart, base)
        if findstart == 1 then
            local line = api.nvim_get_current_line()
            local col0 = math.max(0, vim.fn.col "." - 1)
            local start0 = draft_completion(buf, line, col0, nil)
            return start0 or -3
        end
        local line = api.nvim_get_current_line()
        local col0 = math.max(0, vim.fn.col "." - 1)
        local _, items = draft_completion(buf, line, col0, base)
        return { words = items or {}, refresh = "always" }
    end

    render(buf, { initial = true })

    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        setup_window(win, true)
    end

    local group = api.nvim_create_augroup("acp_inbox_" .. buf, { clear = true })
    api.nvim_create_autocmd("TextChanged", {
        group = group,
        buffer = buf,
        callback = function()
            decorate_rows(buf, snapshots[buf])
            schedule_prune(buf)
        end,
    })
    api.nvim_create_autocmd("TextChangedI", {
        group = group,
        buffer = buf,
        callback = function() decorate_rows(buf, snapshots[buf]) end,
    })
    api.nvim_create_autocmd("InsertLeave", {
        group = group,
        buffer = buf,
        callback = function() decorate_rows(buf, snapshots[buf]) end,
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
            if vim.bo[buf].modified or fork_pending[buf] or creating[buf] then return end
            render(buf)
        end,
    })
    api.nvim_create_autocmd("CursorMoved", {
        group = group,
        buffer = buf,
        callback = function()
            local p = hover_preview
            if not p or p.source_buf ~= buf then return end
            local item = item_at_cursor(buf)
            local pos = api.nvim_win_get_cursor(0)
            if not item or item.uri ~= p.uri or pos[1] ~= p.anchor[1] or pos[2] ~= p.anchor[2] then
                close_hover_preview()
            end
        end,
    })
    api.nvim_create_autocmd("BufWipeout", {
        group = group,
        buffer = buf,
        callback = function()
            if hover_preview and hover_preview.source_buf == buf then close_hover_preview() end
            snapshots[buf] = nil
            fork_pending[buf] = nil
            creating[buf] = nil
            prune_pending[buf] = nil
        end,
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
