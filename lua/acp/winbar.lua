local M = {}

M.SHORT_WIDTH = 72

local SEP = " · "
local SEP_W = vim.api.nvim_strwidth(SEP)

-- Coterie logo: an asterism, three gathered stars. Some fonts advance it
-- two cells, so two spaces keep it clear of the following text; render
-- reserves its width.
local LOGO = "⁂  "
local LOGO_W = vim.api.nvim_strwidth(LOGO)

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
    define("AcpWinbarBusy", 0xe5c07b, 11)
    local defs = {
        "AcpWinbarHarness",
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
end

local function esc(text) return tostring(text):gsub("%%", "%%%%") end

local function hl(name, text) return "%#" .. name .. "#" .. esc(text) end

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

local function render_list(parts)
    local rendered = {}
    for _, p in ipairs(parts) do
        rendered[#rendered + 1] = hl(p.group, p.text)
    end
    return table.concat(rendered, hl("AcpWinbarSep", SEP))
end

function M.ensure_mode_hl()
    local msg = vim.api.nvim_get_hl(0, { name = "ModeMsg", link = false })
    local rule = vim.api.nvim_get_hl(0, { name = "AcpRule", link = false })
    local spec = vim.deepcopy(msg) --[[@as vim.api.keyset.highlight]]
    spec.link = nil
    spec.default = nil
    spec.bold = false
    if type(spec.cterm) == "table" then
        spec.cterm = vim.deepcopy(spec.cterm)
        spec.cterm.bold = nil
        if not next(spec.cterm) then spec.cterm = nil end
    end
    spec.nocombine = true
    if spec.bg == nil then spec.bg = rule.bg end
    if spec.sp == nil then spec.sp = rule.sp end
    if M._mode_hl and vim.deep_equal(M._mode_hl, spec) then return end
    M._mode_hl = spec
    vim.api.nvim_set_hl(0, "AcpWinbarMode", spec)
end

local function counter_entries(info)
    local entries = {}
    local agents = tonumber(info.agent_count) or 0
    if agents > 0 then
        entries[#entries + 1] = {
            kind = "agents",
            full = agents == 1 and "1 agent" or (agents .. " agents"),
            compact = agents == 1 and "1a" or (agents .. "a"),
            group = "AcpWinbarQueue",
        }
    end
    local steer = tonumber(info.steer) or 0
    local queued = tonumber(info.queued) or 0
    local queue = math.max(0, queued - steer)
    if steer > 0 then
        entries[#entries + 1] = {
            kind = "steer",
            full = ("%d steer"):format(steer),
            compact = ("%ds"):format(steer),
            group = "AcpWinbarSteer",
        }
    end
    if queue > 0 then
        entries[#entries + 1] = {
            kind = "queue",
            full = ("%d queue"):format(queue),
            compact = ("%dq"):format(queue),
            group = "AcpWinbarQueue",
        }
    end
    if info.turn == "cancelling" then
        entries[#entries + 1] = {
            kind = "cancelling",
            full = "cancelling",
            compact = "cancel",
            group = "AcpWinbarBusy",
        }
    end
    if type(info.counts) == "table" then
        for _, c in ipairs(info.counts) do
            if type(c) == "table" and type(c.text) == "string" and c.text ~= "" then
                entries[#entries + 1] = {
                    kind = "count",
                    full = c.text,
                    compact = c.text,
                    group = type(c.group) == "string" and c.group or "AcpWinbarQueue",
                }
            end
        end
    end
    return entries
end

local function counter_levels(entries)
    if #entries == 0 then return { "" } end
    local levels, seen = {}, {}
    local function add(parts)
        local rendered = table.concat(parts, hl("AcpWinbarSep", SEP))
        if not seen[rendered] then
            seen[rendered] = true
            levels[#levels + 1] = rendered
        end
    end
    local function build(level)
        local parts = {}
        for _, e in ipairs(entries) do
            local skip = level == 3 and (e.kind == "steer" or e.kind == "queue")
            if not skip then
                local text = (level == 2 or level == 3) and (e.compact or e.full) or e.full
                parts[#parts + 1] = hl(e.group, text)
            end
        end
        return parts
    end
    for level = 1, 3 do
        add(build(level))
    end
    if not seen[""] then levels[#levels + 1] = "" end
    return levels
end

local function tail_entries(info)
    local tail = {}
    if info.agent_name and info.agent_name ~= "" then
        tail[#tail + 1] = { text = info.agent_name, group = "AcpWinbarHarness" }
    end
    local title = type(info.title) == "string" and vim.trim((info.title:gsub("%s+", " "))) or ""
    if title ~= "" then tail[#tail + 1] = { text = title, group = "AcpWinbarContext", title = true } end
    if info.session_id and info.session_id ~= "" then
        tail[#tail + 1] = { text = info.session_id, group = "AcpWinbarContext" }
    end
    return tail
end

function M.render(info)
    ensure_hl()
    info = info or {}
    local width = info.width or 0
    local body_width = width > 0 and math.max(0, width - LOGO_W) or 0

    local entries = counter_entries(info)
    local levels = counter_levels(entries)

    local harness = type(info.harness) == "string" and info.harness or ""
    local ro_on = info.read_only and not (width > 0 and width <= 30)
    local function identity()
        local out = harness ~= "" and hl("AcpWinbarHarness", harness) or ""
        if ro_on then
            local ro = hl("AcpWinbarHarness", "(ro)")
            out = out ~= "" and (out .. " " .. ro) or ro
        end
        return out
    end

    local model_full = type(info.model) == "string" and info.model ~= "" and info.model or nil
    local model_short = type(info.model_short) == "string" and info.model_short ~= "" and info.model_short or model_full
    local model = model_full
    local effort = type(info.effort) == "string" and info.effort ~= "" and info.effort or nil
    local counter_idx = 1

    local function build()
        local left = identity()
        local parts = {}
        if model then parts[#parts + 1] = { text = model, group = "AcpWinbarModel" } end
        if effort then parts[#parts + 1] = { text = effort, group = "AcpWinbarEffort" } end
        local config = render_list(parts)
        if config ~= "" then left = left ~= "" and (left .. hl("AcpWinbarSep", SEP) .. config) or config end
        local counters = levels[counter_idx] or ""
        if counters ~= "" then left = left ~= "" and (left .. hl("AcpWinbarSep", SEP) .. counters) or counters end
        return left, plain_width(left)
    end

    local chosen_left
    local function fit()
        local left, total = build()
        if body_width == 0 or total <= body_width then
            chosen_left = left
            return true
        end
        return false
    end

    local function attempt(apply)
        if chosen_left then return end
        apply()
        fit()
    end

    fit()
    attempt(function()
        if model == model_full and model_short and model_short ~= model_full then model = model_short end
    end)
    attempt(function() effort = nil end)
    attempt(function()
        while not chosen_left and counter_idx < #levels do
            counter_idx = counter_idx + 1
            fit()
        end
    end)
    attempt(function() model = nil end)
    if not chosen_left then chosen_left = build() end

    for _, item in ipairs(tail_entries(info)) do
        local text = item.text
        local include = true
        if item.title then
            if body_width == 0 then
                text = truncate_width(text, 28)
            else
                local used = plain_width(chosen_left)
                local remaining = body_width - used - SEP_W
                if remaining < 6 then
                    include = false
                else
                    text = truncate_width(text, math.min(28, remaining))
                end
            end
        elseif body_width > 0 then
            local used = plain_width(chosen_left)
            if body_width - used < SEP_W + vim.api.nvim_strwidth(text) then include = false end
        end
        if include and text ~= "" then
            local part = hl(item.group, text)
            chosen_left = chosen_left ~= "" and (chosen_left .. hl("AcpWinbarSep", SEP) .. part) or part
        end
    end

    if chosen_left == "" then return "" end
    return hl("AcpWinbarHarness", LOGO) .. chosen_left
end

return M
