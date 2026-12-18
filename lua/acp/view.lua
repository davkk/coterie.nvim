local api = vim.api

local M = {}

function M.normal_window(win)
    if type(win) ~= "number" or not api.nvim_win_is_valid(win) then return false end
    local cfg = api.nvim_win_get_config(win)
    return cfg.relative == ""
end

function M.rightmost_normal_window(tab)
    local best, bestcol = 0, -1
    for _, win in ipairs(api.nvim_tabpage_list_wins(tab or 0)) do
        if M.normal_window(win) then
            local col = api.nvim_win_get_position(win)[2]
            if col >= bestcol then
                best, bestcol = win, col
            end
        end
    end
    return best
end

function M.fallback_main_window()
    local cur = api.nvim_get_current_win()
    if M.normal_window(cur) then return cur end
    for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
        if M.normal_window(win) then return win end
    end
    return api.nvim_get_current_win()
end

function M.card_row_under_cursor(rows, base)
    local cur = api.nvim_win_get_cursor(0)
    local line = cur[1]
    local cell = vim.fn.virtcol "." - 1
    for _, row in ipairs(rows or {}) do
        local top = base and base + row.offset + 1 or row.top
        if row.card then
            local x = row.x or 0
            if line >= top and line <= top + row.height + 1 and cell >= x and cell <= x + row.width + 1 then
                return row
            end
        elseif line == top then
            return row
        end
    end
end

function M.mark_composer(state, ns, buf, row)
    state.composer_mark = api.nvim_buf_set_extmark(buf, ns, row, 0, {
        id = state.composer_mark,
        right_gravity = false,
    })
end

function M.draft_range(state, ns, buf)
    local count = api.nvim_buf_line_count(buf)
    local composer = api.nvim_buf_get_extmark_by_id(buf, ns, state.composer_mark, {})
    local cards = state.card_mark and api.nvim_buf_get_extmark_by_id(buf, ns, state.card_mark, {})
    local finish = cards and cards[1] or count
    -- Joining across the separator leaves the joined line in the transcript.
    local start = math.min(composer[1] + (composer[2] > 0 and 1 or 0), finish)
    return start, finish
end

function M.set_lines(state, buf, first, last, lines)
    local modifiable = vim.bo[buf].modifiable
    local modified = vim.bo[buf].modified
    if not modifiable then vim.bo[buf].modifiable = true end
    if state then state.internal_write = (state.internal_write or 0) + 1 end
    local ok, err = pcall(api.nvim_buf_set_lines, buf, first, last, false, lines)
    if state then
        state.internal_write = math.max(0, (state.internal_write or 1) - 1)
        if state.internal_write == 0 and not state.rendering and state.buf == buf and api.nvim_buf_is_valid(buf) then
            state.shadow_lines = api.nvim_buf_get_lines(buf, 0, -1, false)
        end
    end
    if not modified and vim.bo[buf].modified then vim.bo[buf].modified = false end
    if not modifiable then vim.bo[buf].modifiable = false end
    if not ok then error(err) end
end

function M.draft_has_cursor(state, ns, buf)
    local start, finish = M.draft_range(state, ns, buf)
    local row = api.nvim_win_get_cursor(0)[1]
    return row > start and row <= finish
end

function M.inline_range(state)
    local edit = state.inline_edit
    if not edit or not edit.first then return nil end
    local count = edit.nlines or #edit.lines
    return edit.first, edit.first + count
end

function M.in_inline_edit(state, buf)
    local edit = state.inline_edit
    if not edit or api.nvim_get_current_buf() ~= buf then return false end
    local first, last = M.inline_range(state)
    if not first then return false end
    local row = api.nvim_win_get_cursor(0)[1] - 1
    return row >= first and row < last
end

function M.user_edit_supported(state)
    if state.read_only or state.rewind_pending then return false end
    if not state.cmd or not state.session_id then return false end
    local conn = state.connection
    local job = conn and conn.job or state.job
    if not job then return false end
    local ok, rewind = pcall(require, "acp_rewind")
    return ok and rewind.supported(state.cmd, state.agent_capabilities)
end

function M.row_editable(state, row)
    if state.rewind_pending then return false end
    if state.inline_edit then return false end
    if state.question_rows and state.question_rows[row] then return true end
    if state.read_only then return false end
    if state.queue_rows and state.queue_rows[row] then return state.queue_rows[row].steer_state == nil end
    if state.user_rows and state.user_rows[row] and M.user_edit_supported(state) then return true end
    return false
end

function M.sync_editability(state, ns, buf)
    if api.nvim_get_current_buf() == buf then
        local row = api.nvim_win_get_cursor(0)[1]
        local question_row = state.question_rows and state.question_rows[row] or nil
        local in_question = question_row ~= nil
            and (not state.inline_edit or state.inline_edit.block == question_row)
        local editable = not state.rewind_pending
            and (
                in_question
                or M.in_inline_edit(state, buf)
                or (
                    not state.read_only
                    and (M.draft_has_cursor(state, ns, buf) or M.row_editable(state, row))
                )
            )
        vim.bo[buf].modifiable = editable
        local start, finish = M.draft_range(state, ns, buf)
        state.draft_bounds = { start, finish }
        if not state.inline_edit and not state.rewind_pending then
            local text = table.concat(api.nvim_buf_get_lines(buf, start, finish, false), "\n")
            if not text:match "%S" and #(state.attachments or {}) == 0 and vim.bo[buf].modified then
                vim.bo[buf].modified = false
            end
        end
    end
end

function M.ensure_draft(state, ns, buf)
    local start, finish = M.draft_range(state, ns, buf)
    if start == finish then
        M.set_lines(state, buf, start, start, { "" })
        M.mark_composer(state, ns, buf, start)
        finish = start + 1
        if api.nvim_get_current_buf() == buf then state.draft_bounds = { start, finish } end
    end
    return start, finish
end

function M.pending_card_under_cursor(state, ns)
    local _, finish = M.draft_range(state, ns, state.buf)
    return M.card_row_under_cursor(state.pending_rows, finish)
end

function M.host_window(state)
    local buf = state.buf
    if not buf or not api.nvim_buf_is_valid(buf) then return nil end
    local wins = vim.fn.win_findbuf(buf)
    if state.host_win and api.nvim_win_is_valid(state.host_win) then
        for _, win in ipairs(wins) do
            if win == state.host_win then return win end
        end
    end
    if wins[1] then
        state.host_win = wins[1]
        return wins[1]
    end
    return nil
end

return M
