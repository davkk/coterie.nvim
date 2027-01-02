local M = {}
local uv = vim.uv or vim.loop

---@class Coterie.HistoryEntry
---@field sessionId string Harness session ID.
---@field id? string Stable Coterie token.
---@field buffer? string acp://<project>-<id> or acp://<id>
---@field title? string
---@field cwd? string
---@field harness? string
---@field cmd? string[]
---@field name? string
---@field model? string
---@field effort? string
---@field usage? table
---@field parentAddress? string
---@field workerLinks? Coterie.WorkerLink[]
---@field conversation? table
---@field transcript? string
---@field updatedAt? number|string Epoch seconds or an ISO timestamp from the harness.

local MAX_ENTRIES = 500

local warned = false

function M.path()
    local override = vim.g.acp_history_file
    if type(override) == "string" and override ~= "" then return override end
    return vim.fs.joinpath(vim.fn.stdpath "state", "acp-sessions.json")
end

local function parse_time(value)
    if type(value) == "number" then return math.floor(value) end
    if type(value) ~= "string" then return nil end
    local y, mo, d, h, mi, s = value:match "^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)"
    if not y then return nil end
    local ok, epoch = pcall(os.time, {
        year = tonumber(y) --[[@as integer]],
        month = tonumber(mo) --[[@as integer]],
        day = tonumber(d) --[[@as integer]],
        hour = tonumber(h),
        min = tonumber(mi),
        sec = tonumber(s),
    })
    if not ok or type(epoch) ~= "number" then return nil end
    return epoch
end

local function normalize(entry)
    if type(entry) ~= "table" then return nil end
    local id = entry.sessionId
    if type(id) ~= "string" or id == "" then return nil end
    local title = nil
    if type(entry.title) == "string" then
        title = entry.title:gsub("%s+", " "):match "^%s*(.-)%s*$"
        if title == "" then title = nil end
    end
    local cmd = nil
    if type(entry.cmd) == "table" and #entry.cmd > 0 then
        cmd = {}
        for _, part in ipairs(entry.cmd) do
            if type(part) ~= "string" then
                cmd = nil
                break
            end
            cmd[#cmd + 1] = part
        end
    end
    local function text(value) return type(value) == "string" and value ~= "" and value or nil end
    local usage = nil
    if type(entry.usage) == "table" then
        local used = math.max(0, math.floor(tonumber(entry.usage.used) or 0))
        local size = math.max(0, math.floor(tonumber(entry.usage.size) or 0))
        if used > 0 or size > 0 then usage = { used = used, size = size } end
    end
    return {
        id = text(entry.id),
        sessionId = id,
        title = title,
        cwd = text(entry.cwd),
        harness = text(entry.harness),
        cmd = cmd,
        buffer = text(entry.buffer),
        name = text(entry.name),
        model = text(entry.model),
        effort = text(entry.effort),
        usage = usage,
        parentAddress = text(entry.parentAddress),
        workerLinks = type(entry.workerLinks) == "table" and entry.workerLinks or nil,
        conversation = type(entry.conversation) == "table" and entry.conversation or nil,
        transcript = text(entry.transcript),
        updatedAt = parse_time(entry.updatedAt),
    }
end

local function key_of(entry) return (entry.harness or "") .. "\0" .. entry.sessionId end

local function sort_entries(list)
    table.sort(list, function(a, b)
        local au, bu = a.updatedAt or 0, b.updatedAt or 0
        if au ~= bu then return au > bu end
        return a.sessionId < b.sessionId
    end)
end

local function load()
    local file = io.open(M.path(), "r")
    if not file then return {}, false end
    local content = file:read "*a"
    file:close()
    if not content or content == "" then return {}, false end
    local ok, decoded = pcall(vim.json.decode, content)
    if not ok or type(decoded) ~= "table" then return {}, true end
    local out = {}
    for _, raw in ipairs(decoded) do
        local entry = normalize(raw)
        if entry then out[#out + 1] = entry end
    end
    sort_entries(out)
    return out, false
end

function M.write_file(template, data, destination)
    local fd, path = uv.fs_mkstemp(template)
    assert(fd, path)
    local written, err = uv.fs_write(fd, data, 0)
    local closed, close_err = uv.fs_close(fd)
    if written ~= #data or not closed then
        uv.fs_unlink(path)
        error(err or close_err or "incomplete write to " .. path)
    end
    if not destination then return path end
    local renamed, rename_err = uv.fs_rename(path, destination)
    if renamed then return destination end
    uv.fs_unlink(path)
    error(rename_err)
end

local function merge_into(list, entry)
    local key = key_of(entry)
    if entry.conversation and entry.buffer then
        for _, other in ipairs(list) do
            if other.buffer == entry.buffer and key_of(other) ~= key then other.buffer = nil end
        end
    end
    for i, existing in ipairs(list) do
        if key_of(existing) == key then
            list[i] = {
                id = entry.id or existing.id,
                sessionId = entry.sessionId,
                title = entry.title or existing.title,
                cwd = entry.cwd or existing.cwd,
                harness = entry.harness or existing.harness,
                cmd = entry.cmd or existing.cmd,
                buffer = entry.buffer or existing.buffer,
                name = entry.name or existing.name,
                model = entry.model or existing.model,
                effort = entry.effort or existing.effort,
                usage = entry.usage or existing.usage,
                parentAddress = entry.parentAddress or existing.parentAddress,
                workerLinks = entry.workerLinks or existing.workerLinks,
                conversation = entry.conversation or existing.conversation,
                transcript = entry.transcript or existing.transcript,
                updatedAt = math.max(entry.updatedAt or 0, existing.updatedAt or 0),
            }
            return
        end
    end
    entry.updatedAt = entry.updatedAt or os.time()
    list[#list + 1] = entry
end

--- All recorded sessions, most recently updated first.
---@return Coterie.HistoryEntry[]
function M.list()
    local entries = load()
    return entries
end

---@param entry Coterie.HistoryEntry
---@return Coterie.WorkerLink[]
function M.worker_links(entry)
    if entry.workerLinks then
        local missing = {}
        for _, link in ipairs(entry.workerLinks) do
            if type(link) == "table" and link.uri and not link.name then missing[link.uri] = link end
        end
        if next(missing) then
            for _, other in ipairs(M.list()) do
                local link = missing[other.buffer]
                if link and other.name then link.name = other.name end
            end
        end
        return entry.workerLinks
    end
    if not entry.id or entry.name or entry.conversation then return {} end
    local links = {}
    for _, other in ipairs(M.list()) do
        if other.id == entry.id and key_of(other) ~= key_of(entry) then return {} end
        if other.parentAddress == entry.id and other.buffer then
            table.insert(links, 1, { uri = other.buffer, name = other.name })
        end
    end
    return links
end

--- Merge entries into the store and persist. Returns true on success;
--- failures are reported once and never raise into session code.
---@param entries Coterie.HistoryEntry[]
function M.record_many(entries)
    local valid = {}
    for _, entry in ipairs(entries or {}) do
        local normalized = normalize(entry)
        if normalized then valid[#valid + 1] = normalized end
    end
    if #valid == 0 then return false end
    local ok, err = pcall(function()
        local path = M.path()
        local list, corrupt = load()
        if corrupt then
            os.rename(path, path .. ".bak")
            if not warned then
                warned = true
                vim.notify("ACP: session history was corrupt; backed up to " .. path .. ".bak", vim.log.levels.WARN)
            end
        end
        for _, entry in ipairs(valid) do
            entry.updatedAt = entry.updatedAt or os.time()
            merge_into(list, entry)
        end
        sort_entries(list)
        while #list > MAX_ENTRIES do
            local dropped = table.remove(list)
            if
                dropped
                and type(dropped.transcript) == "string"
                and dropped.transcript:match "^transcript%-[%w_%-]+$"
            then
                pcall(uv.fs_unlink, vim.fs.joinpath(path .. ".d", dropped.transcript))
            end
        end
        local dir = vim.fs.dirname(path)
        if dir and dir ~= "" then vim.fn.mkdir(dir, "p") end
        M.write_file(path .. ".tmp-XXXXXX", vim.json.encode(list), path)
    end)
    if not ok then
        if not warned then
            warned = true
            vim.notify("ACP: could not update session history: " .. tostring(err), vim.log.levels.WARN)
        end
        return false
    end
    return true
end

---@param entry Coterie.HistoryEntry
function M.record(entry) return M.record_many { entry } end

--- Remove entries and their transcript files from the store. Entries are
--- matched by harness + sessionId, like record_many keys them.
---@param entries Coterie.HistoryEntry[] partial entries with sessionId/harness
---@return integer removed
function M.forget(entries)
    local keys = {}
    for _, entry in ipairs(entries or {}) do
        if type(entry) == "table" and type(entry.sessionId) == "string" and entry.sessionId ~= "" then
            keys[key_of(entry)] = true
        end
    end
    if not next(keys) then return 0 end
    local removed, keep = {}, {}
    for _, entry in ipairs(load()) do
        if keys[key_of(entry)] then
            removed[#removed + 1] = entry
        else
            keep[#keep + 1] = entry
        end
    end
    if #removed == 0 then return 0 end
    local path = M.path()
    local ok, err = pcall(function()
        local dir = vim.fs.dirname(path)
        if dir and dir ~= "" then vim.fn.mkdir(dir, "p") end
        M.write_file(path .. ".tmp-XXXXXX", vim.json.encode(keep), path)
    end)
    if not ok then
        if not warned then
            warned = true
            vim.notify("ACP: could not forget session history: " .. tostring(err), vim.log.levels.WARN)
        end
        return 0
    end
    for _, entry in ipairs(removed) do
        if type(entry.transcript) == "string" and entry.transcript:match "^transcript%-[%w_%-]+$" then
            pcall(uv.fs_unlink, vim.fs.joinpath(path .. ".d", entry.transcript))
        end
    end
    return #removed
end

function M.short_id(id)
    if type(id) == "string" and id ~= "" then return vim.fn.strcharpart(id, 0, 12) end
end

--- Exact sessionId match, else a unique prefix match (min length 4).
---@param id string
---@param harness? string
---@return Coterie.HistoryEntry?
function M.find(id, harness)
    if type(id) ~= "string" or id == "" then return nil end
    local entries = load()
    if harness then entries = vim.tbl_filter(function(entry) return entry.harness == harness end, entries) end
    for _, entry in ipairs(entries) do
        if entry.sessionId == id then return entry end
    end
    if #id < 4 then return nil end
    local hit = nil
    for _, entry in ipairs(entries) do
        if entry.sessionId:sub(1, #id) == id then
            if hit then return nil end
            hit = entry
        end
    end
    return hit
end

return M
