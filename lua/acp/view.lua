local api = vim.api
local config = require "acp.config"
local regions = require "acp.regions"

local M = {}

function M.setup_window(win)
    local opts = vim.wo[win][0]
    opts.wrap = true
    opts.linebreak = true
    opts.breakindent = true
    opts.conceallevel = 0
    opts.number = false
    opts.relativenumber = false
    regions.setup_window(win)
end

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

function M.splice(shadow, first, last, lines)
    local count = #shadow
    if first < 0 then first = math.max(0, count + first + 1) end
    if last < 0 then last = math.max(0, count + last + 1) end
    if last > count then last = count end
    if first > last then first = last end
    local delta = #lines - (last - first)
    if delta > 0 then
        for i = count, last + 1, -1 do
            shadow[i + delta] = shadow[i]
        end
    elseif delta < 0 then
        for i = last + 1, count do
            shadow[i + delta] = shadow[i]
        end
        for i = count + delta + 1, count do
            shadow[i] = nil
        end
    end
    for i, line in ipairs(lines) do
        shadow[first + i] = line
    end
    if #shadow == 0 then shadow[1] = "" end
end

function M.set_lines(state, buf, first, last, lines)
    local modifiable = vim.bo[buf].modifiable
    local modified = vim.bo[buf].modified
    if not modifiable then vim.bo[buf].modifiable = true end
    if state then state.internal_write = (state.internal_write or 0) + 1 end
    local ok, err = pcall(api.nvim_buf_set_lines, buf, first, last, false, lines)
    if state then
        state.internal_write = math.max(0, (state.internal_write or 1) - 1)
        if ok and state.buf == buf and api.nvim_buf_is_valid(buf) then
            if state.shadow_lines then
                M.splice(state.shadow_lines, first, last, lines)
            elseif state.internal_write == 0 and not state.rendering then
                state.shadow_lines = api.nvim_buf_get_lines(buf, 0, -1, false)
            end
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

function M.reveal_attachments(buf)
    if vim.fn.line "w$" >= api.nvim_buf_line_count(buf) then return end
    local draft = vim.fn.winsaveview()
    -- Let Neovim account for wrapped lines and folds when bottom-aligning the cards.
    vim.cmd "keepjumps normal! Gzb"
    local bottom = vim.fn.winsaveview()
    draft.topline = math.min(bottom.topline, draft.lnum)
    draft.topfill = bottom.topfill
    draft.skipcol = bottom.skipcol
    vim.fn.winrestview(draft)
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

function M.user_edit_supported(state, block)
    if state.read_only or state.switching or state.rewind_pending then return false end
    if not state.session_id then return false end
    if not block.rewind_cursor and not config.harness_rewind(state.harness, state.cmd) then return false end
    local conn = state.connection
    return conn ~= nil and conn.job ~= nil
end

function M.editable_region(state, row)
    if state.rewind_pending or state.inline_edit then return end
    local region = regions.at(state, row)
    if not region then return end
    if region.kind == "question" then return region end
    if state.read_only then return end
    if region.kind == "queue" and region.target.steer_state == nil then return region end
    if region.kind == "user" and M.user_edit_supported(state, region.target) then return region end
end

function M.sync_editability(state, ns, buf)
    if api.nvim_get_current_buf() ~= buf then return end
    local row = api.nvim_win_get_cursor(0)[1]
    local start, finish = M.draft_range(state, ns, buf)
    state.draft_bounds = { start, finish }
    local draft = not state.read_only and row > start and row <= finish
    local editable = not state.rewind_pending
        and (draft or M.in_inline_edit(state, buf) or M.editable_region(state, row) ~= nil)
    if vim.bo[buf].modifiable ~= editable then vim.bo[buf].modifiable = editable end
    if not state.inline_edit and not state.rewind_pending and vim.bo[buf].modified and #state.attachments == 0 then
        local text = table.concat(api.nvim_buf_get_lines(buf, start, finish, false), "\n")
        if not text:match "%S" then vim.bo[buf].modified = false end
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
