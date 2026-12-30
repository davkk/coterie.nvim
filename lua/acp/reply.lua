local api, fn = vim.api, vim.fn
local M = {}

local function selection(first, last)
    local from, to = fn.getpos "'<", fn.getpos "'>"
    if from[2] == first and to[2] == last then
        return fn.getregion(from, to, { type = fn.visualmode() })
    end
    return api.nvim_buf_get_lines(0, first - 1, last, true)
end

function M.reply(sessions, current, first, last)
    local lines = selection(first, last)
    if not table.concat(lines):match "%S" then return end
    if current then return current.quote(lines, last) end

    local buf = api.nvim_get_current_buf()
    local name = api.nvim_buf_get_name(buf)
    if name ~= "" and vim.bo.buftype == "" then
        local range = first .. (last > first and "-" .. last or "")
        table.insert(lines, 1, name .. ":" .. range)
    end

    local choices, visible = {}, {}
    for _, session in ipairs(sessions) do
        local target = session.buffer()
        if target and api.nvim_buf_is_loaded(target) and not session.agent_info().read_only then
            choices[#choices + 1] = session
            if fn.bufwinid(target) ~= -1 then visible[#visible + 1] = session end
        end
    end
    if #choices == 0 then return vim.notify("Coterie: open a chat before quoting a selection", vim.log.levels.WARN) end
    local function append(target)
        if target then target.quote(lines) end
    end
    if #visible == 1 then return append(visible[1]) end
    vim.ui.select(choices, {
        prompt = "Reply in chat",
        format_item = function(session)
            local info = session.agent_info()
            local title = info.name or info.title or info.first_prompt or info.harness or "Chat"
            return ("%d  %s"):format(info.buf, require("acp.agents").display_name(title))
        end,
    }, append)
end

return M
