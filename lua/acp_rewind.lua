local M = {}

local function cursor_target(state, anchor)
    -- Live ACP v1 prompts have no message ID. The cursor arrives at turn start,
    -- anchored after the preceding entity, even if a steer has since arrived.
    if anchor.position == "after" then return state.turn_prompt end
    if anchor.position ~= "before" or anchor.type ~= "user_message" then return end
    if type(anchor.messageId) ~= "string" or anchor.messageId == "" then return end
    for i = #state.blocks, 1, -1 do
        local block = state.blocks[i]
        if block.kind == "user" and block.message_id == anchor.messageId then return block end
    end
end

function M.update_cursor(state, update)
    local id = update.cursorId
    if type(id) ~= "string" or id == "" then return end
    local cursor = state.cursors[id] or {}
    if cursor.target and cursor.target.rewind_cursor == id then cursor.target.rewind_cursor = nil end
    if update.capabilities == vim.NIL or update.anchor == vim.NIL then
        state.cursors[id] = nil
        return
    end
    if type(update.anchor) == "table" then
        cursor.anchor = update.anchor
        cursor.target = cursor_target(state, cursor.anchor)
    end
    if update.capabilities ~= nil then cursor.capabilities = update.capabilities end
    state.cursors[id] = cursor
    local caps = cursor.capabilities
    if cursor.target and type(caps) == "table" and type(caps.rewind) == "table" then
        cursor.target.rewind_cursor = id
    end
end

function M.truncate(state, target)
    local removed = {}
    local cutting = false
    for i, block in ipairs(state.blocks) do
        if block == target then cutting = true end
        if cutting then
            removed[block] = true
            state.background_tasks[block] = nil
            state.blocks[i] = nil
        end
    end
    if not cutting then return false end
    for id, cursor in pairs(state.cursors) do
        if removed[cursor.target] then state.cursors[id] = nil end
    end
    for _, index in pairs { state.tools, state.plans, state.session_messages } do
        for id, block in pairs(index) do
            if removed[block] then index[id] = nil end
        end
    end
    for id, compaction in pairs(state.compactions) do
        if removed[compaction.block] then state.compactions[id] = nil end
    end
    state.plan_block = nil
    state.prompt_suggestions = nil
    return true
end

return M
