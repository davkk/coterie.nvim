local M = {}

local function cursor_target(transcript, anchor)
    -- Live ACP v1 prompts have no message ID. The cursor arrives at turn start,
    -- anchored after the preceding entity, even if a steer has since arrived.
    if anchor.position == "after" then return transcript.turn_prompt end
    if anchor.position ~= "before" or anchor.type ~= "user_message" then return end
    if type(anchor.messageId) ~= "string" or anchor.messageId == "" then return end
    for i = #transcript.blocks, 1, -1 do
        local block = transcript.blocks[i]
        if block.kind == "user" and block.message_id == anchor.messageId then return block end
    end
end

---@param transcript Coterie.Transcript
function M.update_cursor(transcript, update)
    local id = update.cursorId
    if type(id) ~= "string" or id == "" then return end
    local cursor = transcript.cursors[id] or {}
    if cursor.target and cursor.target.rewind_cursor == id then cursor.target.rewind_cursor = nil end
    if update.capabilities == vim.NIL or update.anchor == vim.NIL then
        transcript.cursors[id] = nil
        return
    end
    if type(update.anchor) == "table" then
        cursor.anchor = update.anchor
        cursor.target = cursor_target(transcript, cursor.anchor)
    end
    if update.capabilities ~= nil then cursor.capabilities = update.capabilities end
    transcript.cursors[id] = cursor
    local caps = cursor.capabilities
    if cursor.target and type(caps) == "table" and type(caps.rewind) == "table" then
        cursor.target.rewind_cursor = id
    end
end

---@param transcript Coterie.Transcript
function M.truncate(transcript, target)
    local removed = {}
    local cutting = false
    for i, block in ipairs(transcript.blocks) do
        if block == target then cutting = true end
        if cutting then
            removed[block] = true
            transcript.background_tasks[block] = nil
            transcript.blocks[i] = nil
        end
    end
    if not cutting then return false end
    for id, cursor in pairs(transcript.cursors) do
        if removed[cursor.target] then transcript.cursors[id] = nil end
    end
    for _, index in pairs { transcript.tools, transcript.plans, transcript.session_messages, transcript.compactions } do
        for id, block in pairs(index) do
            if removed[block] then index[id] = nil end
        end
    end
    return true
end

return M
