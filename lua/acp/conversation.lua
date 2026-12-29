local history = require "acp.history"
local uv = vim.uv or vim.loop
local M = {}

local function directory() return history.path() .. ".d" end

local function snapshot_attachment(att)
    return {
        mime = att.mime,
        data = att.data or vim.base64.encode(att.raw),
        bytes = att.bytes,
        thumbnail = att.thumbnail,
    }
end

-- Keep ACP content and discard connection-local edit points and image handles.
local function snapshot_blocks(blocks)
    local result = {}
    for _, block in ipairs(blocks) do
        local copy = vim.tbl_extend("force", {}, block)
        copy.rewind_cursor = nil
        copy._images = nil
        copy._images_ver = nil
        if copy.attachments then copy.attachments = vim.tbl_map(snapshot_attachment, copy.attachments) end
        if copy.segments then
            copy.segments = vim.tbl_map(function(segment)
                if segment.att then return { type = segment.type, att = snapshot_attachment(segment.att) } end
                return segment
            end, copy.segments)
        end
        if copy.kind ~= "question" then result[#result + 1] = copy end
    end
    return result
end

local function snapshot_path(name)
    assert(type(name) == "string" and name:match "^segment%-%w+$", "invalid ACP transcript snapshot")
    return vim.fs.joinpath(directory(), name)
end

function M.archive(blocks, replace)
    local data = vim.mpack.encode(snapshot_blocks(blocks))
    local dir = directory()
    ---@diagnostic disable-next-line: param-type-mismatch -- :help mkdir() takes numeric permission bits (0700).
    vim.fn.mkdir(dir, "p", 448)
    local path = history.write_file(dir .. "/segment-XXXXXX", data, replace and snapshot_path(replace))
    return vim.fs.basename(path)
end

---@param state Coterie.State
---@param pending_handoff? table
function M.begin_segment(state, previous_harness, harness, cmd, session_id, pending_handoff)
    local segments = vim.list_extend({}, state.conversation and state.conversation.segments or {})
    local snapshot = M.archive(state.transcript.blocks)
    segments[#segments + 1] = {
        harness = previous_harness,
        sessionId = state.session_id,
        snapshot = snapshot,
    }
    local thread = { segments = segments, pendingHandoff = pending_handoff }
    local saved = history.record {
        id = state.token,
        buffer = vim.api.nvim_buf_get_name(state.buf),
        cwd = state.cwd,
        sessionId = session_id,
        harness = harness,
        cmd = cmd,
        name = state.name,
        parentAddress = state.parent_address,
        conversation = thread,
    }
    if saved then return thread end
    uv.fs_unlink(snapshot_path(snapshot))
    error "could not update session history"
end

local function read(name)
    local file = assert(io.open(snapshot_path(name), "rb"))
    local data = file:read "*a"
    file:close()
    local blocks = vim.mpack.decode(data)
    assert(type(blocks) == "table" and vim.islist(blocks), "invalid ACP transcript")
    for _, block in ipairs(blocks) do
        assert(type(block) == "table" and block.kind, "invalid transcript block")
    end
    return blocks
end

function M.restore(segments)
    local blocks = {}
    for _, segment in ipairs(type(segments) == "table" and segments or {}) do
        local ok, saved = pcall(read, type(segment) == "table" and segment.snapshot)
        if ok then
            vim.list_extend(blocks, saved)
        else
            blocks[#blocks + 1] = { kind = "system", text = "Could not read archived transcript: " .. tostring(saved) }
        end
    end
    return blocks
end

---@param state Coterie.State
---@return table[]
function M.blocks(state)
    if not state.archived or #state.archived == 0 then return state.transcript.blocks end
    return vim.list_extend(vim.list_extend({}, state.archived), state.transcript.blocks)
end

return M
