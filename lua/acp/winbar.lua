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
        "AcpWinbarSteer",
        "AcpWinbarHarness",
        "AcpWinbarModel",
        "AcpWinbarEffort",
        "AcpWinbarContext",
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
    local warn = vim.api.nvim_get_hl(0, { name = "DiagnosticWarn", link = false })
    local warning = vim.api.nvim_get_hl(0, { name = "WarningMsg", link = false })
    vim.api.nvim_set_hl(0, "AcpWinbarEdit", {
        fg = (warn and warn.fg) or (warning and warning.fg) or 0xe5c07b,
        bg = rule.bg,
        sp = rule.sp,
        bold = false,
        nocombine = true,
    })
    vim.api.nvim_set_hl(0, "AcpWinbarQuestion", {
        fg = 0xc678dd,
        bg = rule.bg,
        sp = rule.sp,
        bold = false,
        nocombine = true,
    })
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

local function compact_count(n)
    if n < 1000 then return ("%d"):format(math.floor(n)) end
    local value, suffix = n / 1000, "k"
    if n >= 1000000 then
        value, suffix = n / 1000000, "M"
    end
    local rounded = math.floor(value * 10 + 0.5) / 10
    if suffix == "k" and rounded >= 1000 then
        rounded, suffix = math.floor(value / 1000 * 10 + 0.5) / 10, "M"
    end
    local text = ("%.1f"):format(rounded):gsub("%.0$", "")
    return text .. suffix
end

function M.format_context(usage)
    if type(usage) ~= "table" then return nil end
    local size = tonumber(usage.size)
    if not size or size ~= size or size <= 0 or size == math.huge then return nil end
    local used = tonumber(usage.used) or 0
    if used ~= used or used == math.huge then used = 0 end
    if used < 0 then used = 0 end
    return compact_count(used) .. "/" .. compact_count(size)
end

function M.note(info)
    info = info or {}
    local note = info.status
    if type(note) ~= "string" or note == "" then
        if type(info.subagents) == "string" and info.subagents ~= "" then note = info.subagents end
    end
    if type(note) ~= "string" then return "" end
    return note
end

--- Activity slot: toggle2 spinner when busy, static filled box when idle.
--- info.activity: idle|loading|thinking|working
--- info.status: optional activity text shown next to the spinner.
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

--- Full winbar statusline string.
--- info: { activity, queued, steer, question, queued_forms, status, subagents, harness, model, model_short, effort, context, session_id, read_only, editing, width }
--- width nil/0 means unbounded.
function M.render(info, frame_idx)
    ensure_hl()
    info = info or {}
    local width = info.width or 0
    local badges = {}
    if info.question then
        local waiting = info.queued_forms or 0
        local label = waiting > 0 and ("QUESTION +" .. waiting) or "QUESTION"
        badges[#badges + 1] = hl("AcpWinbarQuestion", label)
    end
    if info.agent_alert then
        badges[#badges + 1] = hl("AcpWinbarQuestion", info.agent_alert)
    elseif (info.agent_count or 0) > 0 then
        local label = info.agent_count == 1 and "1 agent" or (info.agent_count .. " agents")
        badges[#badges + 1] = hl("AcpWinbarQueue", label)
    end
    local steer = tonumber(info.steer) or 0
    local queued = tonumber(info.queued) or 0
    local queue = math.max(0, queued - steer)
    if steer > 0 then
        badges[#badges + 1] = hl("AcpWinbarSteer", ("%d steer"):format(steer))
    end
    if queue > 0 then
        badges[#badges + 1] = hl("AcpWinbarQueue", ("%d queue"):format(queue))
    end
    if info.read_only then
        badges[#badges + 1] = hl("AcpWinbarEdit", "READ ONLY")
    elseif info.editing then
        badges[#badges + 1] = hl("AcpWinbarEdit", "EDIT")
    end
    local badge_body = table.concat(badges, hl("AcpWinbarSep", " · "))
    local right = #badges > 0 and ("%=" .. " " .. badge_body) or ""
    local reserved = #badges > 0 and (1 + plain_width(badge_body)) or 0
    local avail = width > 0 and math.max(0, width - reserved) or 0

    local activity_str = M.activity(info, frame_idx)
    local activity_w = plain_width(activity_str)
    local note = M.note(info)
    local activity_sep = note ~= "" and hl("AcpWinbarSep", " · ") or " "
    local activity_sep_w = note ~= "" and SEP_W or 1

    local model_full = info.model
    local model_short = info.model_short or model_full
    local attempts = {}
    local context = info.context
    if type(context) ~= "string" or context == "" then context = nil end
    local function attempt(harness, model, effort, ctx)
        local key = table.concat({ harness or "", model or "", effort or "", ctx or "" }, "\0")
        for _, a in ipairs(attempts) do
            if a.key == key then return end
        end
        attempts[#attempts + 1] = { key = key, harness = harness, model = model, effort = effort, context = ctx }
    end
    if width > 0 and width < M.SHORT_WIDTH and model_short ~= model_full then
        attempt(info.harness, model_short, info.effort, context)
    end
    attempt(info.harness, model_full, info.effort, context)
    attempt(info.harness, model_short, info.effort, context)
    attempt(info.harness, model_short, info.effort, nil)
    attempt(info.harness, model_short, nil, nil)
    attempt(nil, model_short, nil, nil)
    attempt(nil, nil, nil, nil)

    local chosen
    for _, a in ipairs(attempts) do
        local parts = {}
        if a.harness and a.harness ~= "" then parts[#parts + 1] = a.harness end
        if a.model and a.model ~= "" then parts[#parts + 1] = a.model end
        if a.effort and a.effort ~= "" then parts[#parts + 1] = a.effort end
        if a.context and a.context ~= "" then parts[#parts + 1] = a.context end
        local cw = config_width(parts)
        local left_w = activity_w + (cw > 0 and (activity_sep_w + cw) or 0)
        if width == 0 or left_w <= avail then
            chosen = a
            break
        end
    end
    chosen = chosen or attempts[#attempts]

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
    if chosen.context and chosen.context ~= "" then
        config[#config + 1] = hl("AcpWinbarContext", chosen.context)
    end
    local left = activity_str
    if #config > 0 then
        left = left .. activity_sep .. table.concat(config, hl("AcpWinbarSep", " · "))
    end
    local id = info.session_id
    if id and (width == 0 or plain_width(left) + SEP_W + vim.api.nvim_strwidth(id) <= avail) then
        left = left .. hl("AcpWinbarSep", " · ") .. hl("AcpWinbarContext", id)
    end
    return left .. right
end

return M
