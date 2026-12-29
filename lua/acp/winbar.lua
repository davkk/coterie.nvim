local M = {}

M.SHORT_WIDTH = 72

local function ensure_hl()
    if M._hl then return end
    M._hl = true
    local rule = vim.api.nvim_get_hl(0, { name = "AcpRule", link = false })
    local function define(name, fg, ctermfg)
        vim.api.nvim_set_hl(0, name, {
            fg = fg or rule.fg,
            ctermfg = ctermfg,
            bg = rule.bg,
            sp = rule.sp,
            bold = false,
            nocombine = true,
        })
    end
    define("AcpWinbarIdle", 0x98c379, 10)
    define("AcpWinbarBusy", 0xe5c07b, 11)
    define("AcpWinbarAlert", 0xe06c75, 9)
    local defs = {
        "AcpWinbarQueue",
        "AcpWinbarSteer",
        "AcpWinbarModel",
        "AcpWinbarEffort",
        "AcpWinbarContext",
        "AcpWinbarSep",
    }
    for _, name in ipairs(defs) do
        define(name)
    end
    local warn = vim.api.nvim_get_hl(0, { name = "DiagnosticWarn", link = false })
    local warning = vim.api.nvim_get_hl(0, { name = "WarningMsg", link = false })
    define("AcpWinbarEdit", warn.fg or warning.fg or 0xe5c07b)
    define("AcpWinbarQuestion", 0xc678dd)
end

local function esc(text) return tostring(text):gsub("%%", "%%%%") end

local function hl(name, text) return "%#" .. name .. "#" .. esc(text) end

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

function M.activity(info)
    ensure_hl()
    info = info or {}
    local kind = info.activity
    local group = "AcpWinbarIdle"
    if kind == "question" or kind == "failed" or info.question or info.agent_alert then
        group = "AcpWinbarAlert"
    elseif kind == "working" or kind == "thinking" or kind == "loading" then
        group = "AcpWinbarBusy"
    end
    return hl(group, "▪"), group
end

local function plain_width(s) return vim.api.nvim_strwidth((s:gsub("%%#.-#", ""):gsub("%%%%", "%%"))) end

local function truncate_width(text, limit)
    if vim.api.nvim_strwidth(text) <= limit then return text end
    if limit <= 3 then return string.rep(".", math.max(0, limit)) end
    local target = limit - 3
    local n = vim.fn.strchars(text)
    local out = ""
    for i = 0, n - 1 do
        local ch = vim.fn.strcharpart(text, i, 1)
        if vim.api.nvim_strwidth(out .. ch) > target then break end
        out = out .. ch
    end
    return vim.trim(out) .. "..."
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

function M.render(info)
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
    if info.turn == "cancelling" then badges[#badges + 1] = hl("AcpWinbarBusy", "Cancelling") end
    local steer = tonumber(info.steer) or 0
    local queued = tonumber(info.queued) or 0
    local queue = math.max(0, queued - steer)
    if steer > 0 then badges[#badges + 1] = hl("AcpWinbarSteer", ("%d steer"):format(steer)) end
    if queue > 0 then badges[#badges + 1] = hl("AcpWinbarQueue", ("%d queue"):format(queue)) end
    if info.read_only then
        badges[#badges + 1] = hl("AcpWinbarEdit", "READ ONLY")
    elseif info.editing then
        badges[#badges + 1] = hl("AcpWinbarEdit", "EDIT")
    end
    local badge_body = table.concat(badges, hl("AcpWinbarSep", " · "))
    local right = #badges > 0 and ("%=" .. " " .. badge_body) or ""
    local reserved = #badges > 0 and (1 + plain_width(badge_body)) or 0
    local suffix = ""
    if info.agent_name and info.agent_name ~= "" then
        suffix = hl("AcpWinbarSep", " · ") .. hl("AcpWinbarQueue", info.agent_name)
        reserved = reserved + plain_width(suffix)
    end
    local avail = width > 0 and math.max(0, width - reserved) or 0

    local activity_str, activity_group = M.activity(info)
    local activity_w = plain_width(activity_str)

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
        local left_w = activity_w + (cw > 0 and (1 + cw) or 0)
        if width == 0 or left_w <= avail then
            chosen = a
            break
        end
    end
    chosen = chosen or attempts[#attempts]

    local config = {}
    if chosen.harness and chosen.harness ~= "" then config[#config + 1] = hl(activity_group, chosen.harness) end
    if chosen.model and chosen.model ~= "" then config[#config + 1] = hl("AcpWinbarModel", chosen.model) end
    if chosen.effort and chosen.effort ~= "" then config[#config + 1] = hl("AcpWinbarEffort", chosen.effort) end
    if chosen.context and chosen.context ~= "" then config[#config + 1] = hl("AcpWinbarContext", chosen.context) end
    local left = activity_str
    if #config > 0 then left = left .. " " .. table.concat(config, hl("AcpWinbarSep", " · ")) end
    local id = info.session_id
    if id and (width == 0 or plain_width(left) + SEP_W + vim.api.nvim_strwidth(id) <= avail) then
        left = left .. hl("AcpWinbarSep", " · ") .. hl("AcpWinbarContext", id)
    end
    local title = type(info.title) == "string" and vim.trim((info.title:gsub("%s+", " "))) or ""
    if title ~= "" then
        local remaining = avail - plain_width(left) - SEP_W
        if width == 0 or remaining >= 6 then
            local limit = width == 0 and 28 or math.min(28, remaining)
            title = truncate_width(title, limit)
            left = left .. hl("AcpWinbarSep", " · ") .. hl("AcpWinbarContext", title)
        end
    end
    return left .. suffix .. right
end

return M
