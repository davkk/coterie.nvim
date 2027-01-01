local api = vim.api
local ns = api.nvim_create_namespace "acp_regions"
local M = {}

-- Rows are zero-based, end-exclusive. Keep a snapshot for on_lines, which
-- describes the old range after Neovim has already moved the extmarks.
function M.at(state, row, kind)
    local ranges = state.regions
    local lo, hi = 1, #ranges
    while lo <= hi do
        local mid = math.floor((lo + hi) / 2)
        local range = ranges[mid]
        if row <= range.first then
            hi = mid - 1
        elseif row > range.last then
            lo = mid + 1
        else
            if not kind or range.kind == kind then return range end
            return nil
        end
    end
end

function M.target(state, row, kind)
    local range = M.at(state, row, kind)
    return range and range.target
end

local function mark(buf, range)
    local opts = { id = range.id, end_row = range.last, end_col = 0, undo_restore = false }
    if range.kind == "user" or range.kind == "attachment" then
        -- Tint the message text only; a full-width fill reads as a statusline bar.
        opts.hl_group = "AcpUser"
    elseif range.kind == "queue" then
        opts.hl_group = "AcpHint"
        opts.hl_eol = true
        opts.priority = 200
    end
    range.id = api.nvim_buf_set_extmark(buf, ns, range.first, 0, opts)
end

local function sync(range)
    if range.kind == "question" then
        range.target.first, range.target.last = range.first, range.last
    elseif range.kind == "cards" or range.kind == "attachment" then
        for _, card in ipairs(range.target) do
            card.top = range.first + card.offset + 1
            card.line = card.top + 1
        end
    end
end

function M.set_folds(buf, ranges, state)
    local parts, last = {}, 0
    for _, range in ipairs(ranges) do
        if range.kind == "tool_summary" or range.fold then
            local stop = range.last + (range.target.hidden or 0)
            last = stop
            parts[#parts + 1] = range.first .. ":" .. stop
        end
    end
    local sig = buf .. "|" .. table.concat(parts, ",")
    if state and state._fold_sig == sig then return last end
    local levels = {}
    for _, range in ipairs(ranges) do
        if range.kind == "tool_summary" or range.fold then
            local stop = range.last + (range.target.hidden or 0)
            levels[tostring(range.first + 1)] = ">1"
            for row = range.first + 2, stop do
                levels[tostring(row)] = 1
            end
        end
    end
    vim.b[buf].acp_folds = levels
    if state then state._fold_sig = sig end
    return last
end

-- Reassign foldexpr and read it in one Normal command to refresh each window's
-- cache without resetting manually opened folds as zX would.
local rebuild_folds = vim.keycode "<Cmd>let &l:foldexpr = &l:foldexpr | call foldlevel(1)<CR>"

function M.refresh_folds(buf, first, last_fold, force)
    -- New or resized windows can have stale folds even without a text change.
    if not force then
        if not first or first >= last_fold then return end
        if not api.nvim_get_mode().mode:match "^[iR]" then return end
    end
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        api.nvim_win_call(win, function()
            local view = vim.fn.winsaveview()
            vim.cmd("noautocmd normal! " .. rebuild_folds)
            vim.fn.winrestview(view)
        end)
    end
end

function M.setup_window(win, reset)
    local opts = vim.wo[win][0]
    local expr = "get(get(b:, 'acp_folds', {}), v:lnum, 0)"
    -- :restart can restore foldexpr without restoring the empty foldtext.
    if opts.foldtext ~= "" then opts.foldtext = "" end
    if not reset and opts.foldmethod == "expr" and opts.foldexpr == expr then return end
    opts.foldexpr = expr
    opts.foldminlines = 1
    opts.foldlevel = 0
    opts.foldmethod = "expr"
    opts.foldenable = true
    -- Low and medium can change fold boundaries without changing any buffer text.
    if reset then api.nvim_win_call(win, function() vim.cmd "normal! zX" end) end
end

function M.replace(state, ranges)
    api.nvim_buf_clear_namespace(state.buf, ns, 0, -1)
    state.regions = ranges
    for _, range in ipairs(ranges) do
        mark(state.buf, range)
        sync(range)
    end
end

function M.resize(state, range, last)
    local moved = range.last ~= last
    range.last = last
    mark(state.buf, range)
    sync(range)
    if not moved then return end
    -- Only the edited range needs explicit boundary affinity. All subsequent
    -- messages, including adjacent queue entries, move with their extmarks.
    for i = range.index + 1, #state.regions do
        local next_range = state.regions[i]
        local pos = api.nvim_buf_get_extmark_by_id(state.buf, ns, next_range.id, { details = true })
        next_range.first, next_range.last = pos[1], pos[3].end_row
        sync(next_range)
    end
    if range.kind ~= "stream" and range.kind ~= "queue" then
        local last_fold = M.set_folds(state.buf, state.regions, state)
        M.refresh_folds(state.buf, range.first, last_fold)
    end
end

return M
