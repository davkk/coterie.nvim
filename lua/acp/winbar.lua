local M = {}

M.BUSY_FRAMES = { "▫", "▪" }
M.IDLE_FRAME = "▪"
M.SHORT_WIDTH = 72

local function ensure_hl()
    if M._hl then return end
    M._hl = true
    local rule = vim.api.nvim_get_hl(0, { name = "AcpRule", link = false })
    local defs = {
        "AcpWinbarBusy",
        "AcpWinbarQueue",
        "AcpWinbarHarness",
        "AcpWinbarModel",
        "AcpWinbarEffort",
        "AcpWinbarCwd",
        "AcpWinbarBranch",
        "AcpWinbarSep",
    }
    for _, name in ipairs(defs) do
        vim.api.nvim_set_hl(0, name, {
            fg = rule.fg,
            bg = rule.bg,
            sp = rule.sp,
            bold = false,
            nocombine = true,
        })
    end
end

local function esc(text)
    return tostring(text):gsub("%%", "%%%%")
end

local function hl(name, text)
    return "%#" .. name .. "#" .. esc(text)
end

local function frame(frames, frame_idx)
    return frames[(frame_idx or 0) % #frames + 1]
end

--- Plain queued/editing note, or empty string.
function M.note(info)
    info = info or {}
    local kind = info.activity or "idle"
    local note = info.status
    if type(note) ~= "string" or note == "" then
        if kind == "queued" then
            note = ("%d queued"):format(info.queued or 1)
        elseif kind == "editing" then
            note = "editing"
        elseif type(info.subagents) == "string" and info.subagents ~= "" then
            note = info.subagents
        end
    end
    if type(note) ~= "string" then return "" end
    return note
end

--- Activity slot: toggle2 spinner when busy, static filled box when idle.
--- info.activity: idle|loading|thinking|working|queued|editing
--- info.status: optional queued/editing text shown next to the spinner.
function M.activity(info, frame_idx)
    ensure_hl()
    info = info or {}
    local kind = info.activity or "idle"
    local busy = kind == "loading" or kind == "thinking" or kind == "working"
    local spinner = busy and frame(M.BUSY_FRAMES, frame_idx) or M.IDLE_FRAME
    local pieces = { hl("AcpWinbarBusy", spinner) }
    local note = M.note(info)
    if note ~= "" then pieces[#pieces + 1] = hl("AcpWinbarQueue", note) end
    return table.concat(pieces, " ")
end

local function take_tail(s, n)
    if n <= 0 then return "" end
    return vim.fn.strcharpart(s, vim.fn.strchars(s) - n, n)
end

local function fit_branch(branch, budget)
    if not branch or branch == "" or budget <= 0 then return "" end
    if vim.api.nvim_strwidth(branch) <= budget then return branch end
    if budget == 1 then return "…" end
    return "…" .. take_tail(branch, budget - 1)
end

local function display_path(path)
    local home = vim.fn.expand "~"
    if home ~= "" and (path == home or path:sub(1, #home + 1) == home .. "/") then
        return "~" .. path:sub(#home + 1)
    end
    return path
end

local function fit_path(path, budget)
    if not path or path == "" or budget <= 0 then return "" end
    local rel = display_path(path)
    if vim.api.nvim_strwidth(rel) <= budget then return rel end
    if budget == 1 then return "<" end
    local keep = budget - 1
    local out, used = {}, 0
    local chars = vim.fn.split(rel, "\\zs")
    for i = #chars, 1, -1 do
        local cw = vim.api.nvim_strwidth(chars[i])
        if used + cw > keep then break end
        table.insert(out, 1, chars[i])
        used = used + cw
    end
    return "<" .. table.concat(out)
end

local function plain_width(s)
    return vim.api.nvim_strwidth((s:gsub("%%#.-#", ""):gsub("%%%%", "%%")))
end

local SEP_W = 3 -- " · "

local function config_width(parts)
    local w = 0
    for i, p in ipairs(parts) do
        if i > 1 then w = w + SEP_W end
        w = w + vim.api.nvim_strwidth(p)
    end
    return w
end

local function build_place(info, budget)
    local cwd = info.cwd or ""
    local branch = info.branch or ""
    if budget <= 0 or (cwd == "" and branch == "") then return "", 0 end
    local pref = cwd ~= "" and display_path(cwd) or ""
    local branch_full_w = vim.api.nvim_strwidth(branch)
    local need = vim.api.nvim_strwidth(pref)
        + (branch_full_w > 0 and (SEP_W + branch_full_w) or 0)
    local cwd_disp, branch_disp
    if need <= budget then
        cwd_disp, branch_disp = pref, branch
    else
        local branch_budget = 0
        if branch ~= "" then
            branch_budget = math.min(branch_full_w, math.max(4, math.floor(budget * 0.35)))
            if budget < 10 then
                branch_budget = math.min(branch_full_w, math.max(0, budget - 4))
            end
        end
        local cwd_budget = budget - (branch ~= "" and (SEP_W + branch_budget) or 0)
        if cwd_budget < 1 then
            cwd_budget = math.min(budget, 1)
            branch_budget = math.max(0, budget - cwd_budget - SEP_W)
        end
        cwd_disp = fit_path(cwd, cwd_budget)
        branch_disp = fit_branch(branch, branch_budget)
    end
    local pieces = {}
    local plain = 0
    if cwd_disp ~= "" then
        pieces[#pieces + 1] = hl("AcpWinbarCwd", cwd_disp)
        plain = plain + vim.api.nvim_strwidth(cwd_disp)
    end
    if branch_disp ~= "" then
        if plain > 0 then plain = plain + SEP_W end
        pieces[#pieces + 1] = hl("AcpWinbarBranch", branch_disp)
        plain = plain + vim.api.nvim_strwidth(branch_disp)
    end
    return table.concat(pieces, hl("AcpWinbarSep", " · ")), plain
end

--- Full winbar statusline string.
--- info: { activity, queued, status, harness, model, model_short, effort,
---         cwd (full path), branch, width }
--- width nil/0 means unbounded.
function M.render(info, frame_idx)
    ensure_hl()
    info = info or {}
    local width = info.width or 0

    local activity_str = M.activity(info, frame_idx)
    local activity_w = plain_width(activity_str)
    local note = M.note(info)
    local activity_sep = note ~= "" and hl("AcpWinbarSep", " · ") or " "
    local activity_sep_w = note ~= "" and SEP_W or 1
    local config_parts = {}
    if info.harness and info.harness ~= "" then config_parts[#config_parts + 1] = info.harness end
    if info.model and info.model ~= "" then config_parts[#config_parts + 1] = info.model end
    if info.effort and info.effort ~= "" then config_parts[#config_parts + 1] = info.effort end

    local want_place = (info.cwd and info.cwd ~= "") or (info.branch and info.branch ~= "")
    local model_full = info.model
    local model_short = info.model_short or model_full
    local attempts = {}
    local function attempt(harness, model, effort)
        local key = table.concat({ harness or "", model or "", effort or "" }, "\0")
        for _, a in ipairs(attempts) do
            if a.key == key then return end
        end
        attempts[#attempts + 1] = { key = key, harness = harness, model = model, effort = effort }
    end
    if width > 0 and width < M.SHORT_WIDTH and model_short ~= model_full then
        attempt(info.harness, model_short, info.effort)
    end
    attempt(info.harness, model_full, info.effort)
    attempt(info.harness, model_short, info.effort)
    attempt(info.harness, model_short, nil)
    attempt(nil, model_short, nil)

    local chosen, chosen_place, chosen_place_w
    for _, a in ipairs(attempts) do
        local parts = {}
        if a.harness and a.harness ~= "" then parts[#parts + 1] = a.harness end
        if a.model and a.model ~= "" then parts[#parts + 1] = a.model end
        if a.effort and a.effort ~= "" then parts[#parts + 1] = a.effort end
        local cw = config_width(parts)
        local left_w = activity_w + (cw > 0 and (activity_sep_w + cw) or 0)
        local avail = width > 0 and (width - left_w) or math.huge
        local pb = avail - ((want_place and width > 0) and 1 or 0)
        if not want_place then
            if width == 0 or left_w <= width then
                chosen, chosen_place, chosen_place_w = a, "", 0
                break
            end
        elseif width == 0 or pb >= 4 then
            local rendered, pw = build_place(info, pb)
            local total = left_w + (left_w > 0 and pw > 0 and 1 or 0) + pw
            if width == 0 or total <= width then
                chosen, chosen_place, chosen_place_w = a, rendered, pw
                break
            end
        end
    end
    if not chosen then
        local a = attempts[#attempts]
        local parts = {}
        if a.harness and a.harness ~= "" then parts[#parts + 1] = a.harness end
        if a.model and a.model ~= "" then parts[#parts + 1] = a.model end
        if a.effort and a.effort ~= "" then parts[#parts + 1] = a.effort end
        local cw = config_width(parts)
        local left_w = activity_w + (cw > 0 and (activity_sep_w + cw) or 0)
        local avail = width > 0 and math.max(0, width - left_w - 1) or math.huge
        local rendered, pw = build_place(info, avail)
        chosen, chosen_place, chosen_place_w = a, rendered, pw
    end

    local config = {}
    if chosen.harness and chosen.harness ~= "" then
        config[#config + 1] = hl("AcpWinbarHarness", chosen.harness)
    end
    if chosen.model and chosen.model ~= "" then
        config[#config + 1] = hl("AcpWinbarModel", chosen.model)
    end
    if chosen.effort and chosen.effort ~= "" then
        config[#config + 1] = hl("AcpWinbarEffort", chosen.effort)
    end
    local left = activity_str
    if #config > 0 then
        left = left .. activity_sep .. table.concat(config, hl("AcpWinbarSep", " · "))
    end
    if chosen_place ~= "" then
        if left ~= "" then
            return left .. "%=" .. chosen_place
        end
        return "%=" .. chosen_place
    end
    return left
end

return M
