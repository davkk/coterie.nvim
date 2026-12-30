local M = {}

M.METHOD = "_session/steering"

function M.supported(caps)
    if type(caps) ~= "table" then return false end
    local meta = caps._meta
    if type(meta) ~= "table" then return false end
    local steering = meta.steering
    if type(steering) ~= "table" then return false end
    return steering.supported == true
end

---@param item Coterie.Prompt?
function M.is_pending(item) return type(item) == "table" and item.steer_state ~= nil end

---@param queue Coterie.Prompt[]
---@return integer
function M.count(queue)
    local count = 0
    for _, item in ipairs(queue or {}) do
        if M.is_pending(item) then count = count + 1 end
    end
    return count
end

---@param queue Coterie.Prompt[]
---@param outcome? "sent"|"queued"
function M.demote(queue, outcome)
    for _, item in ipairs(queue or {}) do
        if type(item) == "table" then
            local was_pending = item.steer_state ~= nil
            item.steer_state = nil
            if was_pending and type(item.on_steer_settled) == "function" then
                local cb = item.on_steer_settled --[[@as function]]
                item.on_steer_settled = nil
                vim.schedule(function() pcall(cb, outcome or "queued") end)
            end
        end
    end
end

---@param items (Coterie.Prompt|string)[]
---@return ({ type: "text", text: string } | { type: "image", mimeType: string, data: string })[]
function M.prompt_content(items)
    local prompt = {}
    for _, item in ipairs(items or {}) do
        local text = type(item) == "table" and item.text or item
        local attachments = type(item) == "table" and item.attachments or nil
        if type(text) == "string" and text ~= "" then table.insert(prompt, { type = "text", text = text }) end
        for _, att in ipairs(attachments or {}) do
            table.insert(prompt, { type = "image", mimeType = att.mime, data = att.data })
        end
    end
    return prompt
end

return M
