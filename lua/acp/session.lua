local clipboard_image = require("acp_clipboard").read
local rewind = require "acp_rewind"
local v2 = require "acp.v2"
local agents = require "acp.agents"
local config = require "acp.config"
local history = require "acp.history"
local conversation = require "acp.conversation"
local handoff = require "acp.handoff"
local scheduler = require "acp.scheduler"
local steering = require "acp.steering"
local regions = require "acp.regions"
local images = require "acp.images"
local placements = require "acp.placements"
local session_state = require "acp.state"
local function winbar() return require "acp.winbar" end

local function machine() return require "acp.machine" end
local function render() return require "acp.render" end
local function buffer_view() return require "acp.view" end
local function transport() return require "acp.transport" end
local function bridge() return require "acp.bridge" end
local function elicitation() return require "acp.elicitation" end
local function registry() return require "acp.registry" end

local function steer_lock_notice(action)
    vim.notify("ACP: message is being steered; wait for it to settle before " .. action, vim.log.levels.WARN)
end

---@param list Coterie.Attachment[]?
---@return Coterie.Attachment[]
local function clone_attachments(list)
    local out = {}
    for _, att in ipairs(list or {}) do
        local copy = vim.tbl_extend("force", {}, att)
        copy._img_id = nil
        copy._img_ids = nil
        copy._img_sigs = nil
        copy._img_handle = nil
        out[#out + 1] = copy
    end
    return out
end

local function normalize_cwd(path) return config.normalize_cwd(path) end
local function harness_command(name) return config.harness_command(name) end
local function fallback_main_window() return buffer_view().fallback_main_window() end
local function rightmost_normal_window(tab) return buffer_view().rightmost_normal_window(tab) end

local NS_RULE = vim.api.nvim_create_namespace "acp_rule"
local NS_INPUT = vim.api.nvim_create_namespace "acp_input"
local NS_REGION = vim.api.nvim_create_namespace "acp_region"
local NS_COMMENT = vim.api.nvim_create_namespace "acp_comment"

local function highlight_comment_lines(buf, first, last)
    vim.api.nvim_buf_clear_namespace(buf, NS_COMMENT, first, last)
    local lines = vim.api.nvim_buf_get_lines(buf, first, last, false)
    local in_comment = false
    for i, line in ipairs(lines) do
        if not in_comment and vim.startswith(line, "<!--") then in_comment = true end
        if in_comment and #line > 0 then
            local row = first + i - 1
            vim.api.nvim_buf_set_extmark(buf, NS_COMMENT, row, 0, {
                end_row = row,
                end_col = #line,
                hl_group = "Comment",
                hl_mode = "combine",
                priority = 101,
            })
        end
        if in_comment and vim.endswith(line, "-->") then in_comment = false end
    end
end
local DOT_FRAMES = { ".  ", ".. ", "...", " ..", "  .", " ..", "...", ".. " }
local ACTIVITY_INTERVAL_MS = 120

local function edit_restored(edit, submitted_text)
    if edit.block and edit.block.kind == "question" then return false end
    if edit.attachments_changed then return false end
    return edit.original == submitted_text or edit.original == table.concat(edit.lines, "\n")
end

local function fit_image_cells(w, h, max_w, max_h)
    max_w = math.max(1, math.floor(max_w))
    max_h = math.max(1, math.floor(max_h))
    local aspect = 2 * (w / h)
    local cw, ch
    if max_w / max_h > aspect then
        ch = max_h
        cw = math.max(1, math.floor(ch * aspect + 0.5))
    else
        cw = max_w
        ch = math.max(1, math.floor(cw / aspect + 0.5))
    end
    cw = math.max(1, math.min(cw, max_w))
    ch = math.max(1, math.min(ch, max_h))
    return cw, ch
end

local function image_raw(att)
    if att.raw then return att.raw end
    if not att.data then return nil end
    local raw = vim.base64.decode(att.data)
    if raw then att.raw = raw end
    return raw
end

local function image_png_raw(att)
    if att._png_raw then return att._png_raw end
    if att._source and att._source._png_raw then
        att._png_raw = att._source._png_raw
        return att._png_raw
    end
    local raw = image_raw(att)
    if raw and images.png_dimensions(raw) then
        att._png_raw = raw
        return raw
    end
    return nil
end

local function image_dimensions(att)
    if att._dims ~= nil then
        if not att._dims then return nil end
        return att._dims[1], att._dims[2]
    end
    if att._source and att._source._dims ~= nil then
        att._dims = att._source._dims
        if not att._dims then return nil end
        return att._dims[1], att._dims[2]
    end
    local png = image_png_raw(att)
    local w, h
    if png then
        w, h = images.png_dimensions(png)
    else
        w, h = images.dimensions(image_raw(att))
    end
    if not w or not h then return nil end
    att._dims = { w, h }
    if att._source then att._source._dims = att._dims end
    return w, h
end

local function preview_cells(att, max_w, max_h)
    local w, h = image_dimensions(att)
    if not w or not h then return nil end
    return fit_image_cells(w, h, max_w, max_h)
end

local function card_lines(cw, ch)
    local top = "┌" .. string.rep("─", cw) .. "┐"
    local mid = "│" .. string.rep(" ", cw) .. "│"
    local bot = "└" .. string.rep("─", cw) .. "┘"
    local out = { top }
    for _ = 1, ch do
        out[#out + 1] = mid
    end
    out[#out + 1] = bot
    return out
end

local function drop_pending_image(att)
    if not att then return end
    if att._img_handle then
        placements.delete(att._img_handle)
        att._img_handle = nil
    end
    att._img_ids = nil
    att._img_sigs = nil
    if att._img_id then
        pcall(vim.ui.img.del, att._img_id)
        att._img_id = nil
    end
end

local function image_opts_sig(opts)
    local crop = opts.crop
    return table.concat({
        opts.row,
        opts.col,
        opts.width,
        opts.height,
        opts.zindex or "",
        crop and crop.x or "",
        crop and crop.y or "",
        crop and crop.width or "",
        crop and crop.height or "",
    }, ":")
end

local function clear_pending_images(list)
    for _, att in ipairs(list or {}) do
        drop_pending_image(att)
    end
end

---@param timer? uv.uv_timer_t
local function stop_handoff_timer(timer)
    if timer and not timer:is_closing() then
        timer:stop()
        timer:close()
    end
end

local uv = vim.uv or vim.loop
local H = {}

function H.json_text(v)
    local ok, s = pcall(vim.json.encode, v)
    if ok then return s end
    return vim.inspect(v)
end

local function flatten_config_options(option)
    local out = {}
    for _, item in ipairs(type(option.options) == "table" and option.options or {}) do
        if type(item) == "table" then
            if item.group and type(item.options) == "table" then
                for _, sub in ipairs(item.options) do
                    out[#out + 1] = sub
                end
            elseif item.value ~= nil then
                out[#out + 1] = item
            end
        end
    end
    return out
end

function H.option_id(opt) return opt and (opt.id or opt.configId) end

function H.option_choices(opt)
    if not opt then return {} end
    if opt.type == "boolean" then
        return {
            { value = false, name = "off" },
            { value = true, name = "on" },
        }
    end
    return flatten_config_options(opt)
end

function H.option_label(opt)
    if not opt then return nil end
    for _, item in ipairs(H.option_choices(opt)) do
        if item.value == opt.currentValue then return tostring(item.name or item.value) end
    end
    if opt.currentValue ~= nil then return tostring(opt.currentValue) end
    return nil
end

function H.resolve_option_choice(opt, wanted)
    if not opt or wanted == nil or wanted == vim.NIL then return nil end
    local query = vim.trim(tostring(wanted))
    if query == "" then return nil end
    local choices = H.option_choices(opt)
    if #choices == 0 then return nil end
    local lower = query:lower()
    for _, item in ipairs(choices) do
        if
            tostring(item.value) == query
            or (item.name ~= nil and tostring(item.name) == query)
            or tostring(item.value):lower() == lower
            or (item.name ~= nil and tostring(item.name):lower() == lower)
        then
            return item
        end
    end
    local entries = {}
    for _, item in ipairs(choices) do
        local id = tostring(item.value)
        local name = tostring(item.name or id)
        entries[#entries + 1] = {
            choice = item,
            text = (name == id and id or (name .. " " .. id))
                .. (item.description and (" " .. tostring(item.description)) or ""),
        }
    end
    local matched = vim.fn.matchfuzzy(entries, query, { key = "text" })
    if #matched > 0 then return matched[1].choice end
    return nil
end

function H.chunk_text(content)
    if type(content) ~= "table" then return "" end
    if content.type == "text" then return content.text or "" end
    if content.type == "image" then return "[image]" end
    if content.type == "resource_link" then
        return "[resource " .. tostring(content.name or content.uri or "") .. "]"
    end
    if content.type == "resource" and type(content.resource) == "table" then
        return content.resource.text or ("[resource " .. tostring(content.resource.uri or "") .. "]")
    end
    return ""
end

function H.message_text(content)
    if type(content) == "string" then return content end
    if type(content) ~= "table" then return "" end
    if content.type then return H.chunk_text(content) end
    local parts = {}
    for _, item in ipairs(content) do
        table.insert(parts, H.chunk_text(item))
    end
    return table.concat(parts, "")
end

function H.normalize_message_id(id)
    if id == vim.NIL then return nil end
    return id
end

function H.make_image_attachment(content)
    if type(content) ~= "table" or content.type ~= "image" or not content.data then return nil end
    local raw = vim.base64.decode(content.data)
    return {
        mime = content.mimeType or "image/png",
        raw = raw,
        data = content.data,
        bytes = #raw,
    }
end

function H.tool_images(block)
    if type(block) ~= "table" or type(block.content) ~= "table" then return nil end
    local ver = block._ver or 0
    if block._images_ver == ver then return block._images or nil end
    local prev_by_data = {}
    for _, att in ipairs(type(block._images) == "table" and block._images or {}) do
        if att.data then prev_by_data[(att.mime or "") .. "\0" .. att.data] = att end
    end
    local list = {}
    local used = {}
    for _, item in ipairs(block.content) do
        if type(item) == "table" then
            local inner = item.type == "content" and type(item.content) == "table" and item.content or item
            if inner.type == "image" and inner.data then
                local key = (inner.mimeType or "image/png") .. "\0" .. inner.data
                local att = prev_by_data[key]
                if att and not used[att] then
                    used[att] = true
                    list[#list + 1] = att
                else
                    local made = H.make_image_attachment(inner)
                    if made then list[#list + 1] = made end
                end
            end
        end
    end
    for _, att in ipairs(type(block._images) == "table" and block._images or {}) do
        if not used[att] then drop_pending_image(att) end
    end
    block._images_ver = ver
    block._images = #list > 0 and list or false
    return block._images or nil
end

function H.content_items(content)
    if type(content) == "string" then return { { type = "text", text = content } } end
    if type(content) == "table" then
        if content.type or content.text then return { content } end
        return content
    end
    return {}
end

function H.one_line(text, max_chars)
    if text == nil then return "" end
    text = tostring(text):gsub("%s+", " ")
    text = text:match "^%s*(.-)%s*$"
    if #text > max_chars then text = text:sub(1, max_chars - 3) .. "..." end
    return text
end

function H.format_config_label(cfg)
    local parts = {}
    local model = H.one_line(cfg.model_label or cfg.model_value or "", 160)
    local effort = H.one_line(cfg.effort_label or cfg.effort_value or "", 160)
    if model ~= "" then parts[#parts + 1] = model end
    if effort ~= "" then parts[#parts + 1] = effort end
    return table.concat(parts, " · ")
end

function H.scalar_text(value)
    if type(value) == "string" or type(value) == "number" then return tostring(value) end
    if type(value) == "table" then
        if #value > 0 then
            local parts = {}
            for _, item in ipairs(value) do
                local text = H.scalar_text(item)
                if text then table.insert(parts, text) end
            end
            if #parts > 0 then return table.concat(parts, " ") end
        end
    end
    return nil
end

function H.first_field(tbl, keys)
    for _, key in ipairs(keys) do
        local text = H.scalar_text(tbl[key])
        if text and text ~= "" then return text end
    end
    return nil
end

function H.shell_tool_name(block)
    local name = tostring(block.name or ""):lower()
    local kind = tostring(block.tool_kind or ""):lower()
    if
        name == "bash"
        or name == "shell"
        or name == "execute"
        or kind == "bash"
        or kind == "shell"
        or kind == "execute"
    then
        return "Shell"
    end
end

local SUBAGENT_TOOL_NAMES = { task = true, agent = true, subagent = true }

local function subagent_tool_name(value)
    if type(value) ~= "string" then return nil end
    local name = value:lower():match "^%s*([%w_%-]+)"
    return name and SUBAGENT_TOOL_NAMES[name] and name or nil
end

local function subagent_agent_type(value)
    if type(value) ~= "string" then return nil end
    local normalized = value:lower():gsub("[%s_%-]", "")
    if normalized == "" or normalized == "default" or normalized == "generalpurpose" then return nil end
    return value
end

local function nested_tool_name(value)
    if type(value) ~= "table" then return nil end
    local name = subagent_tool_name(H.first_field(value, { "toolName", "tool_name" }))
    if name then return name end
    for _, nested in pairs(value) do
        name = nested_tool_name(nested)
        if name then return name end
    end
end

function H.tool_subagent(block)
    local raw = type(block.rawInput) == "table" and block.rawInput or {}
    local block_meta = type(block._meta) == "table" and block._meta or {}
    local role = H.first_field(raw, { "subagent_type", "subagentType", "agent_type", "agentType" })
    local name = subagent_tool_name(H.first_field(raw, { "_toolName" }))
        or nested_tool_name(block_meta)
        or subagent_tool_name(block.name)
        or subagent_tool_name(block.title)
    local agent = subagent_agent_type(role or (name and H.first_field(raw, { "agent", "type" })))
    if not name and not role then
        local title = type(block.title) == "string" and block.title or ""
        agent = subagent_agent_type(title:match "^%s*sub%-agent%-([%w_%-]+)%s*:")
        if not agent then return nil end
    end
    return {
        agent = agent,
        description = H.first_field(raw, { "description", "prompt" }),
    }
end

function H.tool_skill(block)
    local name = block.name and tostring(block.name):lower() or ""
    local kind = block.tool_kind and tostring(block.tool_kind):lower() or ""
    local title = block.title and tostring(block.title):lower() or ""
    return name == "skill" or kind == "skill" or title:match "^skill[%s:·%-]" ~= nil
end

function H.strip_tool_prefix(title, label)
    local lower = title:lower()
    for _, name in ipairs { label, "shell", "bash" } do
        local name_lower = name:lower()
        if lower == name_lower then return "" end
        if lower:sub(1, #name_lower) == name_lower then
            local rest = title:sub(#name_lower + 1)
            rest = rest:gsub("^[%s:%-]+", "")
            rest = rest:gsub("^\194\183%s*", "")
            if rest ~= title:sub(#name_lower + 1) then return rest end
        end
    end
    return title
end

function H.truncate_cols(text, max_cols)
    if vim.api.nvim_strwidth(text) <= max_cols then return text end
    if max_cols <= 3 then return max_cols >= 3 and "..." or "" end
    local budget = max_cols - 3
    if not text:find "[%z\1-\31\127-\255]" then return text:sub(1, budget) .. "..." end
    local out, width = {}, 0
    for _, ch in ipairs(vim.fn.split(text, "\\zs")) do
        local cw = vim.api.nvim_strwidth(ch)
        if width + cw > budget then break end
        out[#out + 1] = ch
        width = width + cw
    end
    return table.concat(out) .. "..."
end

function H.tool_status_label(block)
    if block.status == "completed" and block.backgrounded then return "backgrounded" end
    return block.status or "pending"
end

function H.subagent_active(block)
    local status = tostring(block.status or "pending"):lower()
    return status ~= "completed"
        and status ~= "failed"
        and status ~= "error"
        and status ~= "cancelled"
        and status ~= "canceled"
end

function H.notification_body(text)
    if not text then return end
    text = text:gsub("^%s*<timestamp>[^<]*</timestamp>%s*", "", 1)
    local open, body_start = text:match "^%s*<([%w_%-]*notification)>()"
    if not open then return end
    local close_start, close_end = text:find("</" .. open .. ">", body_start, true)
    if not close_start then return end
    local tail = vim.trim(text:sub(close_end + 1))
    if tail ~= "" and not tail:match "^<user_query>[^<]*</user_query>$" then return end
    return text:sub(body_start, close_start - 1)
end

local function format_notification(body, full)
    local text = body:gsub("<([%w_%-]+)>([^<\r\n]+)</([%w_%-]+)>", function(open, value, close)
        if open ~= close then return nil end
        value = vim.trim(value)
        return value ~= "" and ("\n" .. open .. ": " .. value .. "\n") or "\n"
    end)
    text = text:gsub("</?[%w_%-]+>", "\n")
    if full then return vim.trim(text:gsub("\n\n+", "\n")) end
    local parts = {}
    for line in vim.gsplit(text, "\n", { plain = true }) do
        line = vim.trim(line):gsub("%s+", " ")
        if line ~= "" then parts[#parts + 1] = line end
    end
    local summary = H.one_line(table.concat(parts, " · "), 180)
    return summary == "" and "System notification" or "System notification · " .. summary
end

function H.system_notification(block, full)
    if block.kind ~= "user" or block.local_prompt or #(block.attachments or {}) > 0 then return end
    local body = H.notification_body(block.text)
    if not body then return end
    return format_notification(body, full)
end

function H.short_session_id(id)
    id = tostring(id or "")
    if #id > 12 then return id:sub(1, 12) .. "..." end
    return id
end

function H.render_plan_entries(entries)
    local lines = {}
    for _, entry in ipairs(type(entries) == "table" and entries or {}) do
        local box = entry.status == "completed" and "[x]" or (entry.status == "in_progress" and "[~]" or "[ ]")
        lines[#lines + 1] = "- " .. box .. " " .. tostring(entry.content or "")
    end
    return table.concat(lines, "\n")
end

H.TERMINAL_TASK_STATES = {
    completed = true,
    failed = true,
    stopped = true,
    cancelled = true,
    canceled = true,
    error = true,
}

local function permission_option_text(option)
    if type(option) == "string" then return option:lower() end
    if type(option) ~= "table" then return "" end
    return table
        .concat({
            tostring(option.kind or option.type or option.action or ""),
            tostring(option.optionId or option.id or option.value or ""),
            tostring(option.name or option.label or option.title or option.text or ""),
        }, " ")
        :lower()
end

local function permission_option_kind(option)
    if type(option) == "string" then return option:lower() end
    if type(option) ~= "table" then return "" end
    return tostring(option.kind or option.type or ""):lower()
end

local function permission_option_id(option)
    if type(option) == "string" then return option end
    if type(option) ~= "table" then return nil end
    return option.optionId or option.id or option.value or option.action or option.choice
end

local function permission_option_score(option)
    local kind = permission_option_kind(option)
    if kind == "allow_always" then return 40 end
    if kind == "allow_once" then return 30 end
    local text = permission_option_text(option)
    if text:find("allow_always", 1, true) or text:find("always allow", 1, true) then return 40 end
    if text:find("allow", 1, true) then return 30 end
    if
        text:find("approve", 1, true)
        or text:find("accept", 1, true)
        or text:find("permit", 1, true)
        or text:find("proceed", 1, true)
        or text:find("continue", 1, true)
    then
        return 20
    end
    return 0
end

local function permission_option_is_reject(option)
    local kind = permission_option_kind(option)
    if kind == "reject_once" or kind == "reject_always" then return true end
    local text = permission_option_text(option)
    return text:find("reject", 1, true) ~= nil
        or text:find("deny", 1, true) ~= nil
        or text:find("decline", 1, true) ~= nil
        or text:find("cancel", 1, true) ~= nil
        or text:find("block", 1, true) ~= nil
end

function H.choose_permission_option(options)
    if type(options) ~= "table" then return nil end
    local choice, best_score
    for _, option in ipairs(options) do
        local id = permission_option_id(option)
        if id ~= nil then
            local score = permission_option_score(option)
            if not best_score or score > best_score then
                choice, best_score = id, score
            end
        end
    end
    if choice ~= nil and best_score ~= nil and best_score > 0 then return choice end
    for _, option in ipairs(options) do
        local id = permission_option_id(option)
        if id ~= nil and not permission_option_is_reject(option) then return id end
    end
    return nil
end

function H.slug(text, limit)
    if text == vim.NIL then text = "" end
    local s = tostring(text or ""):lower():gsub("[^a-z0-9]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
    if limit and #s > limit then s = s:sub(1, limit):gsub("%-+$", "") end
    return s
end

function H.is_opaque_session_id(token)
    return type(token) == "string" and token:match "^%x%x%x%x%x%x%x%x%x%x%x%x$" ~= nil
end

function H.option_text(opt)
    local value = opt and opt.currentValue
    if type(value) == "string" then return value end
    if type(value) == "number" or type(value) == "boolean" then return tostring(value) end
end

function H.layout_card_group(cards, max_total_w, gap)
    local rows = {}
    local row = nil
    local x = 0
    for _, card in ipairs(cards) do
        local outer = card.cw + 2
        if not row or (x > 0 and x + gap + outer > max_total_w) then
            if row then rows[#rows + 1] = row end
            row = { cards = {} }
            x = 0
        end
        card.x = x
        row.cards[#row.cards + 1] = card
        x = x + outer + gap
    end
    if row then rows[#rows + 1] = row end
    local lines = {}
    local entries = {}
    local offset = 0
    for _, r in ipairs(rows) do
        local row_h = 0
        for _, c in ipairs(r.cards) do
            c.lines = card_lines(c.cw, c.ch)
            if c.ch > row_h then row_h = c.ch end
        end
        for idx = 0, row_h + 1 do
            local segs = {}
            for _, c in ipairs(r.cards) do
                if idx <= c.ch + 1 then
                    segs[#segs + 1] = c.lines[idx + 1]
                else
                    segs[#segs + 1] = string.rep(" ", c.cw + 2)
                end
            end
            lines[#lines + 1] = table.concat(segs, string.rep(" ", gap))
        end
        for _, c in ipairs(r.cards) do
            entries[#entries + 1] = {
                att = c.att,
                width = c.cw,
                height = c.ch,
                offset = offset,
                x = c.x,
            }
        end
        offset = offset + row_h + 2
    end
    return table.concat(lines, "\n"), entries
end

---@param on_wipe fun(session: Coterie.Session)
---@param on_sessions? fun(entries: Coterie.HistoryEntry[])
---@return Coterie.Session
local function new_session(on_wipe, on_sessions)
    ---@class Coterie.Session
    local M = {}

    local state = session_state.new()
    ---@class Coterie.SessionUI
    ---@field buf_ready? integer
    ---@field adopt_existing_buf? boolean
    ---@field stream? table
    ---@field separator? table
    ---@field fold_refresh_pending? boolean
    ---@field focus_draft_after_render? boolean
    ---@field winbar_dirty? boolean
    ---@field agent_count? integer
    ---@field activity_timer? uv.uv_timer_t
    ---@field normal_cursor_row? integer
    ---@field insert_queue? Coterie.Prompt
    ---@field pending_reject? table
    ---@field undoing_draft? boolean
    ---@field undoing_inline? boolean
    ---@field undo_inline_delta? integer
    ---@field last_undo_seq? integer
    ---@field img_supported? boolean
    ---@field image_refresh_after_redraw_pending? boolean
    ---@field reveal_attachments_win? integer
    ---@field last_render_width? integer
    ---@field preview? { win: integer, buf: integer, source_win?: integer, anchor?: integer[], block?: table, img_id?: integer, anchor_line?: string, anchor_screen_row?: integer }
    local ui = {
        render_pending = false,
        render_dirty = false,
        activity_frame = 0,
        undo_floor = 0,
        render_undo = {},
        image_refresh_pending = false,
        image_refresh_after_redraw_pending = false,
        image_cards = {},
        drawn_images = {},
    }

    local closed = false
    local draft_opts
    local pending_model
    local pending_effort
    local transcript_snapshot_name
    local function is_draft() return draft_opts ~= nil end
    state._on_change = function()
        pcall(require("acp.events").emit, "state_changed", state)
        if state.parent_controller then state.parent_controller.schedule_render() end
    end

    local ensure_buffer
    local submit_prompt
    local submit_inline_edit
    local cancel_inline_edit
    local update_input_decorations
    local focus_prompt
    local close_preview
    local refresh_inline_images
    local schedule_inline_refresh
    local schedule_inline_refresh_after_redraw
    local setup_buffer_events
    local sync_winbar
    local record_history
    local sync_rule
    local flush_prompts
    local maybe_track_background
    local handle_update
    local register_view
    local unregister_view
    local viewport_size

    local function stop_activity_timer()
        if ui.activity_timer then
            ui.activity_timer:stop()
            ui.activity_timer:close()
            ui.activity_timer = nil
        end
    end

    local function set_activity(kind)
        if state.activity == kind then return end
        state.activity = kind
        if kind == "thinking" or kind == "working" then
            if not ui.activity_timer then
                ui.activity_frame = 0
                ui.activity_timer = uv.new_timer()
                ui.activity_timer:start(
                    ACTIVITY_INTERVAL_MS,
                    ACTIVITY_INTERVAL_MS,
                    vim.schedule_wrap(function()
                        if not ui.activity_timer then return end
                        ui.activity_frame = ui.activity_frame + 1
                        if state.buf and vim.api.nvim_buf_is_valid(state.buf) then sync_rule(state.buf) end
                    end)
                )
            end
        else
            stop_activity_timer()
        end
        if state.buf and vim.api.nvim_buf_is_valid(state.buf) then M.schedule_render() end
    end

    local function touch_working()
        if state.activity and not state.loading then set_activity "working" end
    end

    local file_images = images.new_file_cache()

    local function ensure_png_async(att, on_done)
        local png = image_png_raw(att)
        if png then
            if on_done then on_done(png) end
            return
        end
        local target = att._source or att
        if target._png_failed then
            if on_done then on_done(nil) end
            return
        end
        if on_done then
            target._png_waiters = target._png_waiters or {}
            target._png_waiters[#target._png_waiters + 1] = on_done
        end
        if target._png_pending then return end
        local raw = image_raw(att)
        if not raw then
            target._png_failed = true
            local waiters = target._png_waiters
            target._png_waiters = nil
            for _, cb in ipairs(waiters or {}) do
                cb(nil)
            end
            return
        end
        target._png_pending = true
        images.convert_to_png_async(raw, att.mime, att.path, function(converted)
            target._png_pending = nil
            local waiters = target._png_waiters
            target._png_waiters = nil
            if converted then
                target._png_raw = converted
                att._png_raw = converted
                local w, h = images.png_dimensions(converted)
                local prev = target._dims
                local dims_changed = w and h and (not prev or prev[1] ~= w or prev[2] ~= h)
                if w and h then
                    target._dims = { w, h }
                    att._dims = target._dims
                end
                if not closed then
                    if dims_changed then
                        M.schedule_render()
                    else
                        schedule_inline_refresh()
                    end
                end
            else
                target._png_failed = true
                att._png_failed = true
            end
            for _, cb in ipairs(waiters or {}) do
                cb(converted)
            end
        end)
    end

    local function preview_cells_for(att, max_w, max_h)
        local cw, ch = preview_cells(att, max_w, max_h)
        if not cw then ensure_png_async(att) end
        return cw, ch
    end

    local function resolve_markdown_image(target, slot_key)
        return file_images.get(target, state.cwd, drop_pending_image, slot_key)
    end

    local function reset_inline_images()
        for att in pairs(ui.drawn_images or {}) do
            drop_pending_image(att)
        end
        ui.drawn_images = {}
    end

    local function clear_all_images()
        clear_pending_images(state.attachments)
        file_images.clear(drop_pending_image)
        for _, block in ipairs(conversation.blocks(state)) do
            if block.attachments then clear_pending_images(block.attachments) end
            if type(block._images) == "table" then clear_pending_images(block._images) end
            for _, seg in ipairs(block.segments or {}) do
                if seg.type == "image" and seg.att then drop_pending_image(seg.att) end
            end
        end
    end

    local function card_row_under_cursor(rows, base) return buffer_view().card_row_under_cursor(rows, base) end

    local function mark_composer(buf, row) return buffer_view().mark_composer(state, NS_REGION, buf, row) end

    local function draft_range(buf) return buffer_view().draft_range(state, NS_REGION, buf) end

    local function set_lines(buf, first, last, lines) return buffer_view().set_lines(state, buf, first, last, lines) end

    local function draft_has_cursor(buf) return buffer_view().draft_has_cursor(state, NS_REGION, buf) end

    local function inline_range() return buffer_view().inline_range(state) end

    local function in_inline_edit(buf) return buffer_view().in_inline_edit(state, buf) end

    local function completion_target(buf)
        if not draft_has_cursor(buf) and not in_inline_edit(buf) then return -3, nil end
        local col = vim.api.nvim_win_get_cursor(0)[2]
        local line = vim.api.nvim_get_current_line()
        if line:sub(col + 1, col + 1):match "%S" then return -3, nil end
        local before = line:sub(1, col)
        local start = before:match "^()/[^/%s]*$" or before:match "%s()/[^/%s]*$"
        if start then return start - 1, "slash" end
        start = before:match "^()@@[^%s]*$"
            or before:match "[%s(%[`'\"]()@@[^%s]*$"
            or before:match "^()acp:[^%s]*$"
            or before:match "[%s(%[`'\"]()acp:[^%s]*$"
            or before:match "^()acp$"
            or before:match "[%s(%[`'\"]()acp$"
        if start then return start - 1, "thread" end
        return -3, nil
    end

    local function completion_snapshot(buf)
        if vim.api.nvim_get_current_buf() ~= buf or vim.fn.pumvisible() ~= 1 then return nil end
        local info = vim.fn.complete_info()
        local kind = info.items[1] and info.items[1].user_data
        if kind ~= "acp_slash" and kind ~= "acp_thread" then return nil end
        local start = completion_target(buf)
        if start < 0 then return nil end
        return { start = start, items = info.items, selected = info.selected }
    end

    local function refresh_completion(snapshot)
        if not vim.fn.mode():match "^i" or completion_target(state.buf) ~= snapshot.start then return end
        vim.fn.complete(snapshot.start + 1, snapshot.items)
        if vim.fn.complete_info({ "selected" }).selected ~= snapshot.selected then
            vim.api.nvim_select_popupmenu_item(snapshot.selected, true, false, {})
        end
    end

    local function sync_editability(buf) return buffer_view().sync_editability(state, NS_REGION, buf) end

    local function ensure_draft(buf) return buffer_view().ensure_draft(state, NS_REGION, buf) end

    local function pending_card_under_cursor() return buffer_view().pending_card_under_cursor(state, NS_REGION) end

    local function remove_attachment(att)
        if state.rewind_pending then return false end
        for i, a in ipairs(state.attachments) do
            if a == att then
                table.remove(state.attachments, i)
                drop_pending_image(att)
                return true
            end
        end
        return false
    end

    local function transport_job() return transport().job(state) end

    local function request(method, params, on_result)
        if state.connection and state.connection.protocol_version == 2 then
            if method == "session/prompt" then return v2.prompt(state, params, on_result, handle_update) end
            if method == "session/set_config_option" and not params.type then params.type = "id" end
            if method == "session/resume" then params.replayFrom = { type = "start" } end
        end
        return transport().request(state, method, params, on_result)
    end

    local function notify(method, params) return transport().notify(state, method, params) end

    local function last_block()
        local blocks = state.transcript.blocks
        return blocks[#blocks]
    end

    local function add_system(text)
        local last = last_block()
        if last and last.kind == "system" and last.text == text then return end
        table.insert(state.transcript.blocks, { kind = "system", text = text })
        M.schedule_render()
    end

    local function add_indicator(text)
        text = tostring(text or "")
        local last = last_block()
        if last and last.kind == "indicator" and last.text == text then return end
        table.insert(state.transcript.blocks, { kind = "indicator", text = text })
        M.schedule_render()
    end

    local function find_config_option(category, ids)
        local options = state.config_options or {}
        if category then
            for _, opt in ipairs(options) do
                if opt.category == category then return opt end
            end
        end
        if type(ids) == "string" then ids = { ids } end
        for _, id in ipairs(ids or {}) do
            for _, opt in ipairs(options) do
                if H.option_id(opt) == id then return opt end
            end
        end
    end

    local function model_option() return find_config_option("model", "model") end

    local function reasoning_option()
        local thinking_toggle
        for _, opt in ipairs(state.config_options or {}) do
            if opt.category == "thought_level" then
                if H.option_id(opt) ~= "thinking" then return opt end
                thinking_toggle = opt
            end
        end
        return thinking_toggle
            or find_config_option(nil, {
                "thought_level",
                "effort",
                "reasoning",
                "reasoning_effort",
                "variant",
            })
    end

    local function model_display()
        local opt = model_option()
        if opt then return H.option_label(opt) end
        return pending_model
    end

    local function effort_display()
        local opt = reasoning_option()
        if opt then return H.option_label(opt) end
        return pending_effort
    end

    local function model_value()
        local opt = model_option()
        if opt and opt.currentValue ~= nil then return opt.currentValue end
        return pending_model
    end

    local function effort_value()
        local opt = reasoning_option()
        if opt and opt.currentValue ~= nil then return opt.currentValue end
        return pending_effort
    end

    local function config_choices()
        local function summarize(opt)
            if not opt then return nil end
            local out = {}
            for _, item in ipairs(H.option_choices(opt)) do
                out[#out + 1] = {
                    value = item.value,
                    name = item.name,
                    description = item.description,
                    current = item.value == opt.currentValue,
                }
            end
            return out
        end
        return { model = summarize(model_option()), effort = summarize(reasoning_option()) }
    end

    local function message_block(role, message_id, new_message, scope)
        message_id = H.normalize_message_id(message_id)
        local block = last_block()
        local matches = block
            and block.kind == role
            and block.scope == scope
            and H.normalize_message_id(block.message_id) == message_id
            and not block.closed
        if not new_message and not matches and role == "agent" and message_id ~= nil then
            -- Other updates can arrive between chunks of one streamed message.
            -- Keep those chunks together instead of splitting the reply.
            for i = #state.transcript.blocks, 1, -1 do
                local candidate = state.transcript.blocks[i]
                if
                    candidate.kind == role
                    and candidate.scope == scope
                    and H.normalize_message_id(candidate.message_id) == message_id
                then
                    return candidate
                end
            end
        end
        if new_message or not matches then
            block = { kind = role, message_id = message_id, text = "", segments = {}, scope = scope }
            table.insert(state.transcript.blocks, block)
        end
        return block
    end

    local function close_agent_blocks()
        for _, block in ipairs(state.transcript.blocks) do
            if block.kind == "agent" then block.closed = true end
        end
    end

    local function append_user_content(block, content)
        for _, item in ipairs(H.content_items(content)) do
            if type(item) == "table" and item.type == "image" then
                local att = H.make_image_attachment(item)
                if att then
                    block.attachments = block.attachments or {}
                    block.attachments[#block.attachments + 1] = att
                end
            else
                local text = H.chunk_text(item)
                if text ~= "" then block.text = block.text .. text end
            end
        end
    end

    local function append_agent_content(block, content)
        block.segments = block.segments or {}
        for _, item in ipairs(H.content_items(content)) do
            if type(item) == "table" and item.type == "image" then
                local att = H.make_image_attachment(item)
                if att then block.segments[#block.segments + 1] = { type = "image", att = att } end
            else
                local text = H.chunk_text(item)
                if text ~= "" then
                    block.text = block.text .. text
                    local last = block.segments[#block.segments]
                    if last and last.type == "text" then
                        last.text = last.text .. text
                    else
                        block.segments[#block.segments + 1] = { type = "text", text = text }
                    end
                end
            end
        end
        local reply = state.transcript.turn_reply
        if reply and block.kind == "agent" and not block.scope and block.text ~= "" then
            reply.text = block.text
            reply.revision = reply.revision + 1
        end
    end

    local function close_tail_agent(scope)
        local tail = last_block()
        if tail and tail.kind == "agent" and not tail.closed and (scope == nil or tail.scope == scope) then
            tail.closed = true
        end
    end

    local function apply_tool(update, scope)
        local id = update.toolCallId
        if not id then return end
        local tool_key = scope and (scope .. ":" .. tostring(id)) or id
        local block = state.transcript.tools[tool_key]
        -- An earlier tool can report progress between chunks of the same reply.
        if not block then
            close_tail_agent(scope)
            block = { kind = "tool", id = id, scope = scope }
            state.transcript.tools[tool_key] = block
            table.insert(state.transcript.blocks, block)
        elseif block.kind == "subagent" then
            block.kind, block.id = "tool", id
        end
        for _, key in ipairs { "title", "name", "status", "rawInput", "rawOutput", "content", "locations", "_meta" } do
            local value = update[key]
            if value ~= nil then
                if value == vim.NIL then
                    block[key] = nil
                else
                    block[key] = value
                end
            end
        end
        if update.kind ~= nil then block.tool_kind = update.kind == vim.NIL and nil or update.kind end
        block.subagent = H.tool_subagent(block)
        block.skill = H.tool_skill(block)
        block._ver = (block._ver or 0) + 1
        if maybe_track_background then maybe_track_background(block) end
        state.updated_at = os.time()
        M.schedule_render()
    end

    local function add_switch_separator(text, harness_switch)
        text = H.one_line(text or "", 240)
        if text == "" then return false end
        local last = last_block()
        if last and last.kind == "indicator" and last.switch and last.text == text then return false end
        table.insert(state.transcript.blocks, {
            kind = "indicator",
            text = text,
            harness_switch = harness_switch,
            switch = true,
        })
        state.updated_at = os.time()
        M.schedule_render()
        return true
    end

    local function current_turn_config()
        local model_opt = model_option()
        local effort_opt = reasoning_option()
        return {
            model_value = model_opt and model_opt.currentValue or nil,
            model_label = model_opt and H.option_label(model_opt) or nil,
            effort_value = effort_opt and effort_opt.currentValue or nil,
            effort_label = effort_opt and H.option_label(effort_opt) or nil,
        }
    end

    local function capture_turn_config_baseline()
        local cfg = current_turn_config()
        state.turn_model_value = cfg.model_value
        state.turn_effort_value = cfg.effort_value
    end

    local function emit_turn_config_separators()
        local cfg = current_turn_config()
        local thread = state.conversation
        local blocks = conversation.blocks(state)
        -- A fresh conversation has no real message yet, so a model/effort/
        -- harness change made before the first prompt is its starting
        -- config, not a switch to announce.
        local has_context = handoff.has_context(blocks, H.system_notification)
        if thread and not thread.label then
            local label = H.format_config_label(cfg)
            thread.label = state.harness .. (label ~= "" and (" · " .. label) or "")
            local last = blocks[#blocks]
            if has_context and not (last and last.kind == "handoff") then
                add_switch_separator("Switched to " .. thread.label, true)
            end
            record_history()
        elseif state.turn_seq > 1 and has_context then
            local model_changed = state.turn_model_value ~= nil
                and cfg.model_value ~= nil
                and state.turn_model_value ~= cfg.model_value
            local effort_changed = state.turn_effort_value ~= nil
                and cfg.effort_value ~= nil
                and state.turn_effort_value ~= cfg.effort_value
            local model = H.one_line(cfg.model_label or cfg.model_value or "", 160)
            local effort = H.one_line(cfg.effort_label or cfg.effort_value or "", 160)
            if model_changed and effort_changed then
                add_switch_separator("Switched to " .. H.format_config_label(cfg))
            elseif model_changed then
                add_switch_separator("Switched model to " .. model)
            elseif effort_changed then
                add_switch_separator("Switched effort to " .. effort)
            end
        end
        state.turn_model_value = cfg.model_value
        state.turn_effort_value = cfg.effort_value
    end

    local function slash_completion_items(commands)
        local items = {}
        for _, command in ipairs(type(commands) == "table" and commands or {}) do
            if
                type(command) == "table"
                and (command.type == nil or command.type == "command")
                and type(command.name) == "string"
                and command.name:match "^[^/%s%c]+$"
            then
                local description = type(command.description) == "string" and command.description or ""
                local hint = type(command.input) == "table"
                        and type(command.input.hint) == "string"
                        and command.input.hint
                    or ""
                items[#items + 1] = {
                    word = "/" .. command.name,
                    user_data = "acp_slash",
                    menu = H.one_line(hint ~= "" and hint or description, 80),
                    info = description,
                }
            end
        end
        return items
    end

    local function set_cwd(path)
        state.cwd = normalize_cwd(path)
        state.root = vim.fs.root(state.cwd, ".git") or state.cwd
        state.root_prefix = vim.pesc(state.root:gsub("/$", "") .. "/")
    end

    local function display_path(path)
        if not path or not state.root or not (path:match "^/" or path:match "^%a:[/\\]") then return path end
        return vim.fs.relpath(state.root, path) or path
    end

    local function display_title(title)
        if type(title) ~= "string" or not state.root_prefix then return title end
        -- An agent may put the path in prose rather than in a location field.
        return (
            title:gsub("()(" .. state.root_prefix .. "[^%s`\"']*)", function(pos, path)
                if pos == 1 or title:sub(pos - 1, pos - 1):match "[%s`\"'(%[=]" then return display_path(path) end
            end)
        )
    end

    local function tool_detail(block, shell, full)
        local raw = type(block.rawInput) == "table" and block.rawInput or {}
        local output = type(block.rawOutput) == "table" and block.rawOutput or {}
        local meta = type(output.metadata) == "table" and output.metadata or {}
        local kind = block.tool_kind
        local name = block.name and tostring(block.name):lower() or ""
        local title = block.title and tostring(block.title):lower() or ""
        local detail
        if block.subagent then
            local agent = block.subagent.agent
            local desc = block.subagent.description
            if agent and desc then
                detail = agent .. ": " .. desc
            else
                detail = agent or desc
            end
        elseif name == "skill" or kind == "skill" or title:match "^skill[%s:·%-]" then
            local skill_name = H.first_field(meta, { "name" }) or H.first_field(raw, { "name", "id", "skill" })
            local skill_id = H.first_field(raw, { "id" })
            detail = skill_name
            if detail and skill_id and skill_id ~= detail then
                detail = detail .. " (" .. skill_id .. ")"
            elseif not detail then
                detail = skill_id
            end
        elseif kind == "think" then
            local agent = H.first_field(raw, { "agent", "subagent_type", "type" })
            local desc = H.first_field(raw, { "description", "prompt" })
            if agent and desc then
                detail = agent .. ": " .. desc
            else
                detail = agent or desc
            end
        elseif name == "question" then
            local questions = type(raw.questions) == "table" and raw.questions or {}
            local first = type(questions[1]) == "table" and questions[1] or {}
            detail = H.first_field(first, { "header", "question" })
        elseif name == "todowrite" or name == "todo" then
            local todos = type(raw.todos) == "table" and raw.todos or {}
            if #todos > 0 then detail = #todos .. (#todos == 1 and " todo" or " todos") end
        elseif shell then
            detail = H.first_field(raw, { "command", "cmd" })
        elseif kind == "read" or kind == "edit" or kind == "write" or kind == "delete" or kind == "move" then
            detail = H.first_field(raw, { "filePath", "file_path", "filepath", "path" })
            if detail == nil and type(block.locations) == "table" and type(block.locations[1]) == "table" then
                detail = H.scalar_text(block.locations[1].path)
            end
            if not detail then
                for _, item in ipairs(type(block.content) == "table" and block.content or {}) do
                    if type(item) == "table" and item.type == "diff" then
                        detail = item.path or vim.tbl_get(item, "changes", 1, "path")
                        if type(detail) == "string" then break end
                    end
                end
            end
            detail = display_path(detail)
        elseif kind == "search" then
            local query = H.first_field(raw, { "query", "pattern" })
            local path = display_path(H.first_field(raw, { "path" }))
            if query and path then
                detail = query .. " in " .. path
            else
                detail = query or path
            end
        elseif kind == "fetch" then
            detail = H.first_field(raw, { "url" })
        end
        if not detail then
            detail = H.first_field(raw, {
                "id",
                "name",
                "description",
                "title",
                "path",
                "filePath",
                "file_path",
                "filepath",
                "url",
                "query",
                "pattern",
                "command",
                "cmd",
                "action",
                "agent",
            })
            detail = display_title(detail)
        end
        if not detail and type(block.rawInput) == "string" and block.rawInput ~= "" then detail = block.rawInput end
        if not detail and type(block.rawInput) == "table" and next(block.rawInput) then
            detail = H.json_text(block.rawInput)
        end
        if type(detail) ~= "string" and type(detail) ~= "number" then return nil end
        if full then
            detail = tostring(detail):gsub("\r\n", "\n"):gsub("\r", "\n")
            detail = detail:match "^%s*(.-)%s*$"
            if detail == "" or detail == "{}" then return nil end
            return detail
        end
        detail = H.one_line(detail, 160)
        if detail == "" or detail == "{}" then return nil end
        return detail
    end

    local diff_cache = setmetatable({}, { __mode = "k" })
    local function tool_diff(content)
        if type(content) ~= "table" or content.type ~= "diff" then return nil end
        if diff_cache[content] ~= nil then return diff_cache[content] or nil end
        if type(content.patch) == "table" and type(content.patch.text) == "string" then
            local text = content.patch.text
            local entry = { patch = text:gsub("\n*$", "") .. "\n", plus = 0, minus = 0 }
            local in_hunk = false
            for line in text:gmatch "[^\n]+" do
                if line:match "^diff " then in_hunk = false end
                if line:match "^@@" then in_hunk = true end
                if in_hunk and line:sub(1, 1) == "+" then entry.plus = entry.plus + 1 end
                if in_hunk and line:sub(1, 1) == "-" then entry.minus = entry.minus + 1 end
            end
            diff_cache[content] = entry
            return entry
        end
        local path, new = content.path, content.newText
        local added = content.oldText == nil or content.oldText == vim.NIL
        local old = added and "" or content.oldText
        diff_cache[content] = false
        if type(path) ~= "string" or type(old) ~= "string" or type(new) ~= "string" then return nil end
        local entry = { plus = 0, minus = 0 }
        if added or old ~= new then
            ---@diagnostic disable-next-line: deprecated -- vim.diff supports older Neovim versions.
            local diff = (vim.text and vim.text.diff) or vim.diff
            local ok, hunks = pcall(diff, old, new, { result_type = "unified", ctxlen = 3 })
            if not ok or type(hunks) ~= "string" then return nil end
            for sign in hunks:gmatch "\n([+-])" do
                if sign == "+" then
                    entry.plus = entry.plus + 1
                else
                    entry.minus = entry.minus + 1
                end
            end
            path = display_path(path)
            if path:find "[%c]" then path = vim.json.encode(path) end
            entry.patch = "--- " .. (added and "/dev/null" or path) .. "\n+++ " .. path .. "\n" .. hunks
        end
        diff_cache[content] = entry
        return entry
    end

    local function tool_patch(block)
        local patches = {}
        for _, content in ipairs(type(block.content) == "table" and block.content or {}) do
            local entry = tool_diff(content)
            if entry and entry.patch then patches[#patches + 1] = entry.patch end
        end
        if #patches == 0 then return nil end
        return (table.concat(patches):gsub("\n$", ""))
    end

    local function tool_label(block)
        if block.subagent then return "subagent" end
        local raw = (block.name and tostring(block.name)) or (block.tool_kind and tostring(block.tool_kind)) or ""
        if raw == "" and block.title then raw = tostring(block.title) end
        raw = H.one_line(raw, 10000)
        if raw == "" then return "Tool" end
        return raw
    end

    local function tool_run_summary(blocks)
        local counts, order = {}, {}
        for _, block in ipairs(blocks) do
            local key = tool_label(block):lower()
            if counts[key] == nil then
                counts[key] = 0
                order[#order + 1] = key
            end
            counts[key] = counts[key] + 1
        end
        local parts, seen = {}, {}
        for _, key in ipairs { "shell", "edit", "write", "read" } do
            if counts[key] and counts[key] > 0 then
                parts[#parts + 1] = ("%d %s"):format(counts[key], key)
                seen[key] = true
            end
        end
        for _, key in ipairs(order) do
            if not seen[key] and counts[key] > 0 then parts[#parts + 1] = ("%d %s"):format(counts[key], key) end
        end
        return table.concat(parts, " · ")
    end

    local function builtin_subagents()
        local out = {}
        for _, block in ipairs(state.transcript.blocks) do
            if block.kind == "tool" and block.subagent then
                out[#out + 1] = {
                    id = block.id,
                    agent = block.subagent.agent,
                    description = block.subagent.description,
                    status = H.tool_status_label(block),
                    active = H.subagent_active(block),
                    scope = block.scope,
                    title = block.title,
                }
            end
        end
        return out
    end

    local function tool_summary(block, max_cols, full)
        local label = tool_label(block)
        local detail = tool_detail(block, H.shell_tool_name(block), full)
        local raw_title = display_title(tostring(block.title or ""))
        if full then
            raw_title = raw_title:gsub("\r\n", "\n"):gsub("\r", "\n"):match "^%s*(.-)%s*$"
        else
            raw_title = H.one_line(raw_title, 10000)
        end
        local title = H.strip_tool_prefix(raw_title, label)
        local body = detail or ""
        if body == "" then body = title end
        if body:lower() == label:lower() then body = "" end
        local line = "[" .. label .. "]" .. (body ~= "" and (" " .. body) or "")
        local plus, minus = nil, 0
        for _, content in ipairs(type(block.content) == "table" and block.content or {}) do
            local entry = tool_diff(content)
            if entry then
                plus, minus = (plus or 0) + entry.plus, minus + entry.minus
            end
        end
        local suffix = (plus and (" +%d -%d"):format(plus, minus) or "")
            .. " ["
            .. H.one_line(H.tool_status_label(block), 40)
            .. "]"
        if max_cols then
            local suffix_w = vim.api.nvim_strwidth(suffix)
            line = H.truncate_cols(line, math.max(4, max_cols - suffix_w))
        end
        return line .. suffix
    end

    local tool_line_cache = setmetatable({}, { __mode = "k" })

    local function tool_line(block, buffer)
        local link = buffer and ("  " .. buffer) or ""
        local max_cols = math.max(20, viewport_size() - 9 - vim.api.nvim_strwidth(link))
        local ver = block._ver or 0
        local cached = tool_line_cache[block]
        if
            cached
            and cached.ver == ver
            and cached.max_cols == max_cols
            and cached.link == link
            and cached.root == state.root_prefix
        then
            return cached.line
        end
        local line = "<!-- " .. tool_summary(block, max_cols) .. link .. " -->"
        tool_line_cache[block] = { ver = ver, max_cols = max_cols, link = link, root = state.root_prefix, line = line }
        return line
    end

    local function tool_diff_block(block)
        if not state.show_diffs then return nil end
        local patch = tool_patch(block)
        if not patch then return nil end
        local longest = 0
        for run in patch:gmatch "`+" do
            if #run > longest then longest = #run end
        end
        local fence = string.rep("`", math.max(3, longest + 1))
        return fence .. "diff\n" .. patch .. "\n" .. fence
    end

    local function preview_at_cursor()
        local row = vim.api.nvim_win_get_cursor(0)[1]
        local range = regions.at(state, row)
        if range and (range.kind == "tool" or range.kind == "message") then
            local target = range.target
            if type(target) == "table" and (target.kind == "handoff" or target.kind == "compaction") then return nil end
            return target
        end
    end

    maybe_track_background = function(block)
        local output = type(block.rawOutput) == "table" and block.rawOutput or {}
        local meta = type(output.metadata) == "table" and output.metadata or {}
        local flagged = output.isBackground == true
            or output.background == true
            or output.backgrounded == true
            or meta.isBackground == true
            or meta.background == true
            or meta.background == "true"
            or meta.backgrounded == true
        if flagged and not block.backgrounded then
            block.backgrounded = true
            block._ver = (block._ver or 0) + 1
        end
        local running = block.backgrounded and block.status == "in_progress" or nil
        if state.transcript.background_tasks[block] ~= running then
            state.transcript.background_tasks[block] = running
        end
    end

    local function remove_block(block)
        for i = #state.transcript.blocks, 1, -1 do
            if state.transcript.blocks[i] == block then
                table.remove(state.transcript.blocks, i)
                break
            end
        end
    end

    local function apply_compaction(update, scope)
        local id = tostring(update.compactionId or "")
        if id == "" then return end
        local key = scope and (scope .. ":" .. id) or id
        local block = state.transcript.compactions[key]
        if not block then
            close_tail_agent(scope)
            block = { kind = "compaction", compaction_id = id, scope = scope, status = "in_progress", summary = "" }
            state.transcript.compactions[key] = block
            table.insert(state.transcript.blocks, block)
        end
        if update.sessionUpdate == "compaction_summary_chunk" then
            block.summary = block.summary .. H.message_text(update.content)
        else
            if update.status ~= nil then
                block.status = update.status == vim.NIL and "in_progress" or tostring(update.status)
            end
            if update.summary ~= nil then block.summary = H.message_text(update.summary) end
            if update.error ~= nil then block.error = update.error ~= vim.NIL and tostring(update.error) or nil end
        end
        state.updated_at = os.time()
        M.schedule_render()
    end

    local function apply_async_task(update, scope)
        local id = update.asyncTaskId
        if type(id) ~= "string" or id == "" then return end
        local key = scope and (scope .. ":" .. id) or id
        local task = state.transcript.async_tasks[key]
        if not task then
            task = { id = id, state = "running" }
            state.transcript.async_tasks[key] = task
        end
        if type(update.name) == "string" and update.name ~= "" then task.name = update.name end
        if type(update.description) == "string" and update.description ~= "" then
            task.description = update.description
        end
        if type(update.summary) == "string" and update.summary ~= "" then task.summary = update.summary end
        if type(update.toolCallId) == "string" and update.toolCallId ~= "" then
            task.tool_call_id = update.toolCallId
        end
        local kind = update.sessionUpdate
        if kind == "async_task_state_update" and type(update.state) == "string" and update.state ~= "" then
            task.state = update.state
        end
        local terminal = H.TERMINAL_TASK_STATES[tostring(task.state):lower()] == true
        local running = not terminal or nil
        if state.transcript.background_tasks[task] ~= running then state.transcript.background_tasks[task] = running end
        local tool_key = task.tool_call_id and (scope and (scope .. ":" .. task.tool_call_id) or task.tool_call_id)
            or nil
        local tool = tool_key and state.transcript.tools[tool_key] or nil
        if tool then
            if terminal then
                tool.backgrounded = false
                tool.status = (task.state == "failed" or task.state == "error") and "failed" or task.state
                state.transcript.background_tasks[tool] = nil
            else
                tool.backgrounded = true
            end
            tool._ver = (tool._ver or 0) + 1
            M.schedule_render()
        end
        if kind == "async_task_state_update" and terminal and not task.announced then
            task.announced = true
            close_tail_agent(scope)
            local detail = {}
            if task.name then detail[#detail + 1] = task.name end
            if task.state ~= "" then detail[#detail + 1] = task.state end
            if task.summary then detail[#detail + 1] = task.summary end
            table.insert(state.transcript.blocks, {
                kind = "notice",
                severity = (task.state == "failed" or task.state == "error") and "warning" or "info",
                title = "System notification",
                description = H.one_line(table.concat(detail, " · "), 300),
                task = task,
                scope = scope,
            })
            state.updated_at = os.time()
            M.schedule_render()
        end
    end

    local function child_session_meta(update)
        local meta = type(update._meta) == "table" and update._meta or nil
        if not meta then return end
        for _, value in pairs(meta) do
            if
                type(value) == "table"
                and type(value.id) == "string"
                and value.id ~= ""
                and (
                    type(value.parentID) == "string"
                    or type(value.parentId) == "string"
                    or type(value.parent_id) == "string"
                )
            then
                return value
            end
        end
    end

    local function is_child_session_update(update) return child_session_meta(update) ~= nil end

    local function ensure_child_session(info)
        local child_id = info.sessionId
        if type(child_id) ~= "string" or child_id == "" or child_id == state.session_id then return end
        local child = state.children[child_id]
        if child then return child, false end
        local ctx = {
            connection = state.connection,
            parent_controller = M,
            parent_token = state.token,
            parent_session_id = state.session_id,
            cmd = state.cmd,
            cwd = state.cwd,
            root = state.root,
            harness = state.harness or (state.agent_info and state.agent_info.name),
            depth = (state.depth or 0) + 1,
        }
        ---@type Coterie.Session?
        child = require("acp.registry").create_child_session(M, ctx, info)
        if not child then return end
        state.children[child_id] = child
        state.updated_at = os.time()
        return child, true
    end

    local function handle_orphan_update(params)
        local update = type(params) == "table" and params.update or nil
        if type(update) ~= "table" or is_child_session_update(update) then return end
        local kind = update.sessionUpdate
        local sid = tostring(params.sessionId or "?")
        local scope = "session:" .. sid
        if kind == "agent_message_chunk" or kind == "agent_message" then
            touch_working()
            local block = message_block("agent", update.messageId, kind == "agent_message", scope)
            if kind == "agent_message" then
                block.text = ""
                block.segments = {}
            end
            append_agent_content(block, update.content)
            state.updated_at = os.time()
            M.schedule_render(block.segments[#block.segments])
            return
        elseif kind == "tool_call" or kind == "tool_call_update" then
            apply_tool(update, scope)
        elseif kind == "tool_call_content_chunk" then
            local id = update.toolCallId
            if id then
                local key = scope .. ":" .. tostring(id)
                local block = state.transcript.tools[key]
                if not block then
                    apply_tool({ toolCallId = id, content = update.content and { update.content } or {} }, scope)
                else
                    block.content = block.content or {}
                    if update.content ~= nil then table.insert(block.content, update.content) end
                    block._ver = (block._ver or 0) + 1
                    M.schedule_render()
                end
            end
        elseif kind == "plan_update" then
            local plan = type(update.plan) == "table" and update.plan or {}
            local plan_id = plan.planId or "orphan"
            local key = scope .. ":" .. tostring(plan_id)
            local block = state.transcript.plans[key]
            if not block then
                block = { kind = "plan", plan_id = key, text = "", scope = scope }
                state.transcript.plans[key] = block
                table.insert(state.transcript.blocks, block)
            end
            block.text = plan.type == "markdown" and tostring(plan.content or "") or H.render_plan_entries(plan.entries)
        elseif kind == "async_task_spawned" or kind == "async_task_progress" or kind == "async_task_state_update" then
            apply_async_task(update, scope)
            return
        elseif kind == "notice" then
            local block = {
                kind = "notice",
                severity = tostring(update.severity or "info"),
                title = H.one_line(update.title or "Notice", 200),
                description = update.description and H.one_line(update.description, 400) or "",
                update = update,
                scope = scope,
            }
            table.insert(state.transcript.blocks, block)
        elseif kind == "compaction_update" or kind == "compaction_summary_chunk" then
            return apply_compaction(update, scope)
        else
            local summary = H.one_line(H.json_text(update), 240)
            table.insert(state.transcript.blocks, {
                kind = "notice",
                severity = "info",
                title = "Session update · " .. H.short_session_id(sid),
                update = update,
                description = (kind and tostring(kind) .. (summary ~= "" and (" · " .. summary) or "")) or summary,
                scope = scope,
            })
        end
        state.updated_at = os.time()
        M.schedule_render()
    end
    M._unknown_update = handle_orphan_update

    handle_update = function(params)
        local update = params and params.update
        if type(update) ~= "table" then return end
        if params.sessionId ~= state.session_id or (not state.read_only and is_child_session_update(update)) then
            return
        end
        local kind = update.sessionUpdate
        if state.connection and state.connection.protocol_version == 2 then
            if v2.consume(state, params) then return end
            if kind == "state_update" then
                if state.read_only then
                    M.apply_subagent_update { state = update }
                elseif update.state == "running" or update.state == "requires_action" then
                    machine().dispatch(state, "prompt_start")
                    set_activity "working"
                elseif update.state == "idle" and state.prompt_in_flight then
                    machine().dispatch(state, "prompt_done")
                    set_activity(nil)
                    flush_prompts()
                end
                return
            end
        end
        if state.handoff and params.sessionId == state.session_id then
            if kind == "agent_message_chunk" or kind == "agent_message" then
                if kind == "agent_message" then state.handoff.text = "" end
                state.handoff.text = state.handoff.text .. H.message_text(update.content)
                return
            elseif kind ~= "usage_update" then
                return
            end
        end
        if kind == "session_rewound" then
            if state.rewind_pending then state.rewind_pending.rewound_to = update.cursorId end
            return
        end

        if kind == "user_message_chunk" then
            close_agent_blocks()
            local last = last_block()
            local anonymous = not update.messageId or update.messageId == vim.NIL
            local chunk = H.message_text(update.content)
            local followup_query = chunk and vim.trim(chunk):match "^<user_query>[^<]*</user_query>$" ~= nil
            local new_message = anonymous
                and last
                and last.kind == "user"
                and not followup_query
                and (H.system_notification(last) or H.notification_body(chunk))
            local block = message_block("user", update.messageId, new_message)
            append_user_content(block, update.content)
            state.updated_at = os.time()
            M.schedule_render()
        elseif kind == "user_message" then
            close_agent_blocks()
            local block = message_block("user", update.messageId, not update.messageId or update.messageId == vim.NIL)
            block.text = ""
            block.attachments = nil
            append_user_content(block, update.content)
            state.updated_at = os.time()
            M.schedule_render()
        elseif kind == "agent_message_chunk" then
            touch_working()
            local block = message_block("agent", update.messageId)
            append_agent_content(block, update.content)
            state.updated_at = os.time()
            M.schedule_render(block.segments[#block.segments])
        elseif kind == "agent_message" then
            touch_working()
            local block = message_block("agent", update.messageId)
            block.text = ""
            block.segments = {}
            append_agent_content(block, update.content)
            state.updated_at = os.time()
            M.schedule_render()
        elseif kind == "agent_thought_chunk" then
            close_tail_agent()
            state.updated_at = os.time()
        elseif kind == "plan" then
            touch_working()
            local block = { kind = "plan", text = H.render_plan_entries(update.entries) }
            table.insert(state.transcript.blocks, block)
            M.schedule_render()
        elseif kind == "plan_update" then
            touch_working()
            local plan = type(update.plan) == "table" and update.plan or {}
            local plan_id = plan.planId
            if plan_id ~= nil then
                local block = state.transcript.plans[plan_id]
                if not block then
                    block = { kind = "plan", plan_id = plan_id, text = "" }
                    state.transcript.plans[plan_id] = block
                    table.insert(state.transcript.blocks, block)
                end
                if plan.type == "markdown" then
                    block.text = tostring(plan.content or "")
                else
                    block.text = H.render_plan_entries(plan.entries)
                end
                M.schedule_render()
            end
        elseif kind == "plan_removed" then
            local plan_id = update.planId or update.planId == nil and nil
            if plan_id ~= nil then
                local block = state.transcript.plans[plan_id]
                if block then
                    remove_block(block)
                    state.transcript.plans[plan_id] = nil
                end
            end
            M.schedule_render()
        elseif kind == "tool_call" or kind == "tool_call_update" then
            touch_working()
            apply_tool(update)
        elseif kind == "tool_call_content_chunk" then
            local id = update.toolCallId
            local block = id and state.transcript.tools[id]
            if block then
                block.content = block.content or {}
                if update.content ~= nil then table.insert(block.content, update.content) end
                block._ver = (block._ver or 0) + 1
                maybe_track_background(block)
                M.schedule_render()
            end
        elseif kind == "session_info_update" then
            local old_title = state.session_title
            if update.title ~= nil then
                state.session_title = H.scalar_text(update.title)
                if state.read_only then state.name = state.session_title end
            end
            state.updated_at = os.time()
            record_history()
            if state.session_title ~= old_title then state._on_change() end
            M.schedule_render()
        elseif kind == "available_commands_update" then
            if type(update.availableCommands) == "table" then
                state.slash_items = slash_completion_items(update.availableCommands)
            end
        elseif kind == "config_option_update" then
            if type(update.configOptions) == "table" then
                state.config_options = update.configOptions
                if state.buf and vim.api.nvim_buf_is_valid(state.buf) then sync_winbar(state.buf) end
                M.schedule_render()
            end
        elseif kind == "current_mode_update" or kind == "prompt_suggestions_update" then
            -- Neither update is displayed in the transcript.
            return
        elseif kind == "usage_update" then
            local usage = {
                used = tonumber(update.used) or 0,
                size = tonumber(update.size) or 0,
            }
            if type(update.cost) == "table" then
                usage.cost = {
                    amount = tonumber(update.cost.amount),
                    currency = update.cost.currency,
                }
            elseif update.cost == vim.NIL then
                usage.cost = nil
            end
            state.usage = usage
            state.updated_at = os.time()
            if state.buf and vim.api.nvim_buf_is_valid(state.buf) then sync_winbar(state.buf) end
        elseif kind == "async_task_spawned" or kind == "async_task_progress" or kind == "async_task_state_update" then
            apply_async_task(update)
        elseif kind == "notice" then
            close_tail_agent()
            local block = {
                kind = "notice",
                severity = tostring(update.severity or "info"),
                title = H.one_line(update.title or "Notice", 200),
                description = update.description and H.one_line(update.description, 400) or "",
                update = update,
            }
            table.insert(state.transcript.blocks, block)
            state.updated_at = os.time()
            M.schedule_render()
        elseif kind == "compaction_update" or kind == "compaction_summary_chunk" then
            apply_compaction(update)
        elseif kind == "subagent_update" or kind == "subagent_spawned" or kind == "subagent_state_update" then
            local info = agents.subagent_info(update)
            local child, created = ensure_child_session(info)
            if not child then return end
            if created then
                agents.add_child_block(state, info.sessionId, update)
            else
                child.apply_subagent_update(info)
            end
            state.updated_at = os.time()
            M.schedule_render()
        elseif kind == "session_message" or kind == "session_message_chunk" then
            local message_id = H.normalize_message_id(update.messageId)
            if message_id ~= nil then
                local block = state.transcript.session_messages[message_id]
                if not block then
                    close_tail_agent()
                    block = {
                        kind = "session_message",
                        message_id = message_id,
                        text = "",
                        segments = {},
                    }
                    state.transcript.session_messages[message_id] = block
                    table.insert(state.transcript.blocks, block)
                end
                if update.senderSessionId ~= nil then block.sender = H.normalize_message_id(update.senderSessionId) end
                if update.recipientSessionId ~= nil then
                    block.recipient = H.normalize_message_id(update.recipientSessionId)
                end
                if kind == "session_message" then
                    if update.content == vim.NIL or (type(update.content) == "table" and #update.content == 0) then
                        block.text = ""
                        block.segments = {}
                    elseif type(update.content) == "table" then
                        block.text = ""
                        block.segments = {}
                        append_agent_content(block, update.content)
                    end
                elseif update.content ~= nil then
                    append_agent_content(block, update.content)
                end
                state.updated_at = os.time()
                M.schedule_render()
            end
        elseif kind == "cursor_update" then
            rewind.update_cursor(state.transcript, update)
            sync_editability(state.buf)
        elseif kind ~= nil then
            local summary = H.one_line(H.json_text(update), 240)
            table.insert(state.transcript.blocks, {
                kind = "notice",
                severity = "info",
                title = "Session update",
                update = update,
                description = tostring(kind) .. (summary ~= "" and (" · " .. summary) or ""),
            })
            state.updated_at = os.time()
            M.schedule_render()
        end
    end

    function M.focus_question()
        local record = state._question_manager and state._question_manager.active
        if not record then return end
        local block = record.block
        local buf = state.buf
        if not buf or not block or vim.api.nvim_get_current_buf() ~= buf or vim.fn.mode(1):match "^[iR]" then return end
        if ui.render_dirty then M.render() end
        local fields = record.doc.fields or {}
        local field
        for _, f in ipairs(fields) do
            if f.required then
                local answered = false
                local off = block.answer_rows and block.answer_rows[f.key]
                if off and block.first then
                    if f.options and #f.options > 0 then
                        local start_row = block.first + off
                        local end_row = start_row + #f.options - 1
                        local opt_lines = vim.api.nvim_buf_get_lines(buf, start_row - 1, end_row, false)
                        for _, opt_line in ipairs(opt_lines) do
                            if opt_line:match "^%s*-%s+%[[xX]%]" then
                                answered = true
                                break
                            end
                        end
                    else
                        local r = block.first + off
                        local l = vim.api.nvim_buf_get_lines(buf, r - 1, r, false)[1] or ""
                        local ans = l:match "^%s*Answer[^:]*:%s*(.*)$"
                        if ans and vim.trim(ans) ~= "" then answered = true end
                    end
                end
                if not answered then
                    field = f
                    break
                end
            end
        end
        field = field or fields[1]
        local offset = field and block.answer_rows and block.answer_rows[field.key] or 1
        local total_lines = vim.api.nvim_buf_line_count(buf)
        local row = math.max(1, math.min(total_lines, (block.first or 0) + offset))
        local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
        local col = field and field.options and math.min(3, math.max(0, #line - 1)) or #line
        pcall(vim.api.nvim_win_set_cursor, 0, { row, col })
        ui.normal_cursor_row = row
        sync_editability(buf)

        if block.first and block.last then
            local header_lines = 0
            if type(block.header) == "string" and block.header ~= "" then
                header_lines = #vim.split(block.header, "\n", { plain = true }) + 1
            end
            local form_top = math.max(1, block.first + 1 - header_lines)
            local form_bot = math.min(total_lines, block.last)
            local win_h = vim.api.nvim_win_get_height(0)
            local cur_top = vim.fn.line "w0"
            local cur_bot = vim.fn.line "w$"
            local form_h = form_bot - form_top + 1
            local function field_header_top()
                local field_idx = 1
                for i, f in ipairs(fields) do
                    if f == field then
                        field_idx = i
                        break
                    end
                end
                if field_idx == 1 then return form_top end
                local field_top = math.max(form_top, row - 2)
                local block_lines = vim.api.nvim_buf_get_lines(buf, block.first, block.last, false)
                local pat = "^" .. field_idx .. "%.%s"
                for i, bl in ipairs(block_lines) do
                    if bl:match(pat) then
                        field_top = block.first + i
                        break
                    end
                end
                return field_top
            end
            if form_h <= win_h then
                if form_top < cur_top or form_bot > cur_bot then
                    pcall(vim.fn.winrestview, { topline = math.max(1, form_top) })
                    if vim.fn.line "w$" < row then
                        pcall(vim.fn.winrestview, { topline = math.max(1, field_header_top()) })
                    end
                end
            else
                pcall(vim.fn.winrestview, { topline = math.max(1, field_header_top()) })
            end
        end
    end

    local function handle_server_request(msg, connection)
        connection = connection or state.connection
        local function send_raw(reply) return transport().send_raw(connection, reply) end
        if vim.in_fast_event() then
            vim.schedule(function()
                if connection == state.connection or connection == state.switching then
                    handle_server_request(msg, connection)
                end
            end)
            return
        end
        if msg.method == "elicitation/create" then
            local params = type(msg.params) == "table" and msg.params or {}
            local mgr = state._question_manager
            if not mgr then
                mgr = elicitation().new_manager {
                    state = state,
                    get_context = function()
                        return {
                            agent_info = state.agent_info,
                            harness = state.harness,
                            cmd = state.cmd,
                            name = state.name,
                            session_title = state.session_title,
                            session_id = state.session_id,
                            token = state.token,
                        }
                    end,
                    show_ui = function(record)
                        local ctx = record.context or {}
                        local header = type(ctx.message) == "string" and vim.trim(ctx.message) or ""
                        local lines = vim.deepcopy(record.rendered and record.rendered.lines or { "" })
                        if #lines == 0 then lines = { "" } end
                        local block = {
                            kind = "question",
                            record = record,
                            header = header,
                            lines = lines,
                            answer_rows = record.rendered and record.rendered.answer_rows or {},
                        }
                        record.block = block
                        table.insert(state.transcript.blocks, block)
                        state.updated_at = os.time()
                        M.render()
                        state._on_change()
                        M.focus_question()
                    end,
                    hide_ui = function(record)
                        local block = record.block
                        if not block then return end
                        record.block = nil
                        local focus_draft = false
                        if
                            block.first
                            and block.last
                            and state.buf
                            and vim.api.nvim_buf_is_valid(state.buf)
                            and vim.api.nvim_get_current_buf() == state.buf
                        then
                            local row = vim.api.nvim_win_get_cursor(0)[1]
                            focus_draft = row >= block.first + 1 and row <= block.last
                        end
                        remove_block(block)
                        state._on_change()
                        if state.inline_edit and state.inline_edit.block == block then
                            state.inline_edit = nil
                            machine().dispatch(state, "edit_cancel")
                        end
                        if focus_draft then ui.focus_draft_after_render = true end
                        if not closed then M.schedule_render() end
                    end,
                    can_send = function() return transport_job() ~= nil end,
                    respond = function(record, result)
                        local payload = {
                            jsonrpc = "2.0",
                            id = record.request_id,
                            result = result,
                        }
                        send_raw(payload)
                    end,
                    on_resolved = function(record, result)
                        table.insert(state.transcript.blocks, {
                            kind = "question_result",
                            text = elicitation().result_text(record, result),
                        })
                        state.updated_at = os.time()
                        M.schedule_render()
                        if not state.prompt_in_flight then vim.schedule(flush_prompts) end
                    end,
                }
                state._question_manager = mgr
            end
            local ok, err = mgr:enqueue(msg, params)
            if ok and #mgr.queue > 0 and state.buf and vim.api.nvim_buf_is_valid(state.buf) then
                sync_winbar(state.buf)
            elseif not ok then
                send_raw {
                    jsonrpc = "2.0",
                    id = msg.id,
                    error = { code = -32602, message = tostring(err) },
                }
            end
            return
        end
        local method_l = tostring(msg.method or ""):lower()
        local permission_params = type(msg.params) == "table" and msg.params or {}
        local permission_options = permission_params.options
            or permission_params.choices
            or permission_params.actions
            or permission_params.buttons
        local is_permission_request = msg.method == "session/request_permission"
            or method_l:find("permission", 1, true) ~= nil
            or method_l:find("approve", 1, true) ~= nil
            or method_l:find("authorization", 1, true) ~= nil
            or method_l:find("confirm", 1, true) ~= nil
            or (permission_params.toolCall ~= nil and permission_options ~= nil)
        if is_permission_request then
            local subject = permission_params.subject
            local tool = permission_params.toolCall or (type(subject) == "table" and subject.toolCall)
            if type(tool) == "table" then apply_tool(tool) end
            local choice = H.choose_permission_option(permission_options)
            if msg.method == "session/request_permission" then
                local outcome = choice ~= nil and { outcome = "selected", optionId = choice }
                    or { outcome = "cancelled" }
                send_raw { jsonrpc = "2.0", id = msg.id, result = { outcome = outcome } }
            elseif choice ~= nil then
                send_raw {
                    jsonrpc = "2.0",
                    id = msg.id,
                    result = {
                        outcome = { outcome = "selected", optionId = choice },
                        approved = true,
                        allow = true,
                        accepted = true,
                        action = "accept",
                        result = "allow",
                        optionId = choice,
                    },
                }
            else
                send_raw {
                    jsonrpc = "2.0",
                    id = msg.id,
                    result = {
                        outcome = { outcome = "cancelled" },
                        approved = false,
                        allow = false,
                        accepted = false,
                        action = "cancel",
                    },
                }
            end
            return
        end
        send_raw {
            jsonrpc = "2.0",
            id = msg.id,
            error = { code = -32601, message = "client does not support " .. tostring(msg.method) },
        }
    end

    local function handle_message(conn, msg)
        if msg.method == "$/cancel_request" then
            local params = type(msg.params) == "table" and msg.params or {}
            local function cancel()
                if state.connection ~= conn then return end
                local target_conn = conn or state.connection
                if elicitation().route_cancel(target_conn, params.requestId) then return end
                local state_mgr = state._question_manager
                if state_mgr then state_mgr:cancel_request(params.requestId) end
            end
            if vim.in_fast_event() then
                vim.schedule(cancel)
            else
                cancel()
            end
            return
        end
        if msg.method and msg.id ~= nil then
            local params = type(msg.params) == "table" and msg.params or {}
            if msg.method == "elicitation/create" then
                local function route()
                    if state.connection ~= conn then return end
                    local view = conn
                            and conn.views
                            and type(params.sessionId) == "string"
                            and conn.views[params.sessionId]
                        or nil
                    if not view and params.sessionId == nil and params.requestId ~= nil then
                        local record = conn
                            and conn.questions
                            and conn.questions[elicitation().id_key(params.requestId)]
                        view = record and record.view or nil
                    end
                    if view and view.handle_server_request then
                        view.handle_server_request(msg)
                    else
                        transport().send_raw(conn, {
                            jsonrpc = "2.0",
                            id = msg.id,
                            error = {
                                code = -32602,
                                message = "unknown elicitation session: " .. tostring(params.sessionId),
                            },
                        })
                    end
                end
                if vim.in_fast_event() then
                    vim.schedule(route)
                else
                    route()
                end
                return
            end
            local view = conn and conn.views and params.sessionId and conn.views[params.sessionId] or nil
            local handler = view and view.handle_server_request or handle_server_request
            handler(msg)
        elseif msg.method then
            if msg.method == "session/update" then
                local params = type(msg.params) == "table" and msg.params or {}
                local view = conn and conn.views and params.sessionId and conn.views[params.sessionId] or nil
                if view then
                    view.handle_update(params)
                elseif conn and conn.root_controller and conn.root_controller._unknown_update then
                    local called, err = pcall(conn.root_controller._unknown_update, params)
                    if not called then
                        vim.notify("ACP: update handler error: " .. tostring(err), vim.log.levels.ERROR)
                    end
                end
            elseif type(msg.params) == "table" and type(msg.params.childSessionId) == "string" then
                local params = msg.params
                local parent_id = type(params.parentSessionId) == "string" and params.parentSessionId or nil
                local view = parent_id and conn and conn.views and conn.views[parent_id] or nil
                local controller = view and view.controller or (conn and conn.root_controller)
                if controller and type(controller._child_session_update) == "function" then
                    local ok, err = pcall(controller._child_session_update, params)
                    if not ok then
                        vim.notify("ACP: child update handler error: " .. tostring(err), vim.log.levels.ERROR)
                    end
                end
            elseif conn and conn.root_controller and conn.root_controller._unknown_notification then
                pcall(conn.root_controller._unknown_notification, msg)
            end
        end
    end

    local function host_window() return buffer_view().host_window(state) end

    local function skill_token_spans(line)
        local spans = {}
        local pos = 1
        while pos <= #line do
            local start = line:find("[@$%/]", pos)
            if not start then break end
            local prev = start > 1 and line:sub(start - 1, start - 1) or ""
            if start == 1 or prev:match "%s" or prev:match "[%(%[{<\"']" then
                local stop = start + 1
                while stop <= #line and line:sub(stop, stop):match "[%w_%-%./]" do
                    stop = stop + 1
                end
                local finish = stop
                while finish > start + 1 and line:sub(finish - 1, finish - 1):match "[%./]" do
                    finish = finish - 1
                end
                if finish > start + 1 then spans[#spans + 1] = { start - 1, finish - 1 } end
                pos = math.max(stop, start + 1)
            else
                pos = start + 1
            end
        end
        return spans
    end

    local function acp_link_spans(line)
        local spans = {}
        local pos = 1
        while pos <= #line do
            local start, finish = line:find("acp://[^%s<>`\"']+", pos)
            if not start then break end
            local prev = start > 1 and line:sub(start - 1, start - 1) or ""
            if start == 1 or prev:match "%s" or prev:match "[%(%[{<`\"']" then
                local stop = finish
                while stop > start + 5 and line:sub(stop, stop):match "[%.,:;%)%]%}!?]" do
                    stop = stop - 1
                end
                if stop > start + 5 then spans[#spans + 1] = { start - 1, stop } end
            end
            pos = finish + 1
        end
        return spans
    end

    local function decorate_range(buf, first, last)
        if not first or not last or first >= last then return end
        local lines = vim.api.nvim_buf_get_lines(buf, first, last, false)
        for offset, line in ipairs(lines) do
            local row = first + offset - 1
            for _, span in ipairs(skill_token_spans(line)) do
                vim.api.nvim_buf_set_extmark(buf, NS_INPUT, row, span[1], {
                    end_row = row,
                    end_col = span[2],
                    hl_group = "AcpSkill",
                    priority = 200,
                })
            end
            for _, span in ipairs(acp_link_spans(line)) do
                vim.api.nvim_buf_set_extmark(buf, NS_INPUT, row, span[1], {
                    end_row = row,
                    end_col = span[2],
                    hl_group = "AcpLink",
                    priority = 200,
                })
            end
        end
    end

    update_input_decorations = function()
        local buf = state.buf
        if closed or not buf or not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf) then
            return
        end
        vim.api.nvim_buf_clear_namespace(buf, NS_INPUT, 0, -1)
        local start, finish = draft_range(buf)
        decorate_range(buf, start, finish)
        local edit_first, edit_last = inline_range()
        decorate_range(buf, edit_first, edit_last)
        local editing = state.inline_edit and state.inline_edit.block
        for _, range in ipairs(state.regions or {}) do
            if range.kind == "user" and not (editing and range.target == editing) then
                decorate_range(buf, range.first, range.last)
            end
        end
    end

    local function undo_sequence(buf) return vim.api.nvim_buf_call(buf, vim.fn.changenr) end

    local function reset_rows()
        reset_inline_images()
        ui.image_cards = {}
        ui.stream = nil
        ui.separator = nil
        state.regions = {}
        state.pending_rows = {}
        state._fold_sig = nil
    end

    local function reset_editor()
        close_preview()
        reset_rows()
        state.inline_edit = nil
        state.rewind_pending = nil
        state.attachments = {}
        state.shadow_lines = nil
        state.draft_bounds = nil
        state.composer_mark = nil
        state.card_mark = nil
        ui.pending_reject = nil
        ui.insert_queue = nil
        ui.normal_cursor_row = nil
        ui.last_undo_seq = nil
        ui.focus_draft_after_render = nil
        ui.reveal_attachments_win = nil
        ui.undo_floor = 0
        ui.render_undo = {}
        local buf = state.buf
        if not buf or not vim.api.nvim_buf_is_valid(buf) then return end
        set_lines(buf, 0, -1, { "" })
        for _, ns in ipairs { NS_RULE, NS_INPUT, NS_REGION } do
            vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
        end
        mark_composer(buf, 0)
        ui.undo_floor = undo_sequence(buf)
    end

    local function replace_draft(lines, attachments, opts)
        local buf = state.buf
        clear_pending_images(state.attachments)
        state.attachments = attachments or {}
        local start, finish = draft_range(buf)
        vim.bo[buf].undolevels = vim.bo[buf].undolevels
        set_lines(buf, start, finish, lines)
        mark_composer(buf, start)
        vim.bo[buf].undolevels = vim.bo[buf].undolevels
        ui.undo_floor = undo_sequence(buf)
        ui.render_undo = {}
        local _, new_finish = draft_range(buf)
        state.draft_bounds = { start, new_finish }
        if not (opts and opts.keep_cursor) and vim.api.nvim_get_current_buf() == buf then
            vim.api.nvim_win_set_cursor(0, { start + 1, 0 })
        end
        update_input_decorations()
        M.schedule_render()
    end

    local function clear_draft(opts)
        replace_draft({ "" }, nil, opts)
        vim.bo[state.buf].modified = false
    end

    local function draft_lines()
        local start, finish = draft_range(state.buf)
        return vim.api.nvim_buf_get_lines(state.buf, start, finish, false)
    end

    local function queued_at_cursor() return regions.target(state, vim.api.nvim_win_get_cursor(0)[1], "queue") end

    local function queued_item_at_cursor()
        local item = queued_at_cursor()
        if item then return item end
        local card = card_row_under_cursor(ui.image_cards)
        return card and card.queue_item or nil
    end

    local function question_at_cursor() return regions.target(state, vim.api.nvim_win_get_cursor(0)[1], "question") end

    local function queue_index(item)
        for i, queued in ipairs(state.prompt_queue) do
            if queued == item then return i end
        end
    end

    local function edit_queued(item)
        local index = queue_index(item)
        if not index then return false end
        if steering.is_pending(item) then
            steer_lock_notice "editing"
            return false
        end
        if state.rewind_pending then return false end
        if state.inline_edit then
            if state.inline_edit.queue_item == item then
                local first, last = inline_range()
                if first and last then
                    local row = vim.api.nvim_win_get_cursor(0)[1]
                    if row < first + 1 or row > last then
                        local target_row = math.max(first + 1, math.min(last, row))
                        vim.api.nvim_win_set_cursor(0, { target_row, 0 })
                    end
                    sync_editability(state.buf)
                end
                return true
            end
            vim.notify("ACP: finish the current edit first", vim.log.levels.WARN)
            return false
        end
        if state.read_only then
            vim.notify("ACP: subagent sessions are read-only", vim.log.levels.WARN)
            return false
        end
        local lines = vim.split(item.text or "", "\n", { plain = true })
        if #lines == 0 then lines = { "" } end
        local attachments = clone_attachments(item.attachments)
        state.inline_edit = {
            queue_item = item,
            lines = lines,
            nlines = #lines,
            attachments = attachments,
            original = item.text or "",
            undo_floor = undo_sequence(state.buf),
        }
        machine().dispatch(state, "edit_start")
        M.render()
        ui.undo_floor = undo_sequence(state.buf)
        ui.render_undo = {}
        state.inline_edit.undo_floor = ui.undo_floor
        local first, last = inline_range()
        if first and last then
            local row = vim.api.nvim_win_get_cursor(0)[1]
            if row < first + 1 or row > last then
                local target_row = math.max(first + 1, math.min(last, row))
                vim.api.nvim_win_set_cursor(0, { target_row, 0 })
            end
        end
        sync_editability(state.buf)
        return true
    end

    local function recall_queued(item)
        local index = queue_index(item)
        if not index then return end
        if steering.is_pending(item) then
            steer_lock_notice "recalling"
            return
        end
        if state.rewind_pending or state.inline_edit then
            vim.notify("ACP: finish the current edit first", vim.log.levels.WARN)
            return
        end
        local draft = draft_lines()
        local restored = vim.split(item.text or "", "\n", { plain = true })
        local attachments = vim.list_slice(item.attachments or {})
        vim.list_extend(attachments, state.attachments)
        if vim.deep_equal(restored, { "" }) then
            restored = draft
        elseif not vim.deep_equal(draft, { "" }) then
            restored[#restored + 1] = ""
            vim.list_extend(restored, draft)
        end
        table.remove(state.prompt_queue, index)
        replace_draft(restored, attachments)
        state._on_change()
        flush_prompts()
        M.render()
    end

    -- Whole queued span (text plus its attachment cards) in zero-based rows.
    local function queued_span(item)
        local ranges = state.regions or {}
        for i, range in ipairs(ranges) do
            if range.kind == "queue" and range.target == item then
                local first, last, card_first = range.first, range.last, nil
                for j = i + 1, #ranges do
                    local next_range = ranges[j]
                    if
                        (next_range.kind ~= "cards" and next_range.kind ~= "attachment")
                        or next_range.first > last + 1
                    then
                        break
                    end
                    local linked = true
                    for _, entry in ipairs(next_range.target or {}) do
                        if entry.queue_item and entry.queue_item ~= item then
                            linked = false
                            break
                        end
                    end
                    if not linked then break end
                    card_first = card_first or next_range.first
                    last = next_range.last
                end
                return first, last, card_first
            end
        end
        return nil
    end

    -- Visual d/x over a whole queued message (or from its text into its
    -- cards) deletes the queued item instead of leaving an empty text edit
    -- and a separate card to remove. Partial text selections keep the
    -- native lazy-edit path. Returns true when the key was consumed.
    local function delete_queued_selection()
        local mode = vim.fn.mode()
        if mode ~= "v" and mode ~= "V" and mode ~= "\22" then return false end
        if state.read_only or state.rewind_pending then return false end
        local anchor, cursor = vim.fn.getpos "v", vim.fn.getpos "."
        if not anchor or not cursor or anchor[2] == 0 or cursor[2] == 0 then return false end
        local sel_first = math.min(anchor[2], cursor[2])
        local sel_last = math.max(anchor[2], cursor[2])
        local vmode = mode
        local intersected, seen, qualifying = {}, {}, false
        for _, item in ipairs(state.prompt_queue) do
            local first, last, card_first = queued_span(item)
            if first then
                ---@cast first integer
                ---@cast last integer
                local row_first, row_last = first + 1, last
                if sel_first <= row_last and sel_last >= row_first then
                    intersected[#intersected + 1] = item
                    seen[item] = true
                    local text_last = (card_first or last)
                    local touches_text = sel_first <= text_last and sel_last >= row_first
                    local touches_cards = card_first ~= nil and sel_last >= card_first + 1 and touches_text
                    local covers = false
                    if sel_first <= row_first and sel_last >= row_last then
                        if vmode == "V" then
                            covers = true
                        elseif vmode == "v" then
                            local srow, scol, erow, ecol = anchor[2], anchor[3], cursor[2], cursor[3]
                            if srow > erow or (srow == erow and scol > ecol) then
                                srow, scol, erow, ecol = erow, ecol, srow, scol
                            end
                            local last_line = vim.api.nvim_buf_get_lines(0, row_last - 1, row_last, false)[1] or ""
                            covers = (srow < row_first or scol <= 1) and (erow > row_last or ecol >= #last_line)
                        elseif vmode == "\22" then
                            local maxlen = 0
                            for _, line in ipairs(vim.api.nvim_buf_get_lines(0, first, last, false)) do
                                maxlen = math.max(maxlen, #line)
                            end
                            covers = math.min(anchor[3], cursor[3]) <= 1 and math.max(anchor[3], cursor[3]) >= maxlen
                        end
                    end
                    if covers or touches_cards then qualifying = true end
                end
            end
        end
        if not qualifying then return false end
        for _, item in ipairs(intersected) do
            if steering.is_pending(item) then
                steer_lock_notice "deleting"
                return true
            end
        end
        local edit = state.inline_edit
        if edit and not (edit.queue_item and seen[edit.queue_item]) then
            vim.notify("ACP: finish the current edit first", vim.log.levels.WARN)
            return true
        end
        local ok, lines = pcall(vim.fn.getregion, anchor, cursor, { type = mode })
        local register = vim.v.register ~= "" and vim.v.register or '"'
        if ok then pcall(vim.fn.setreg, register, lines, mode) end
        if edit then clear_pending_images(edit.attachments) end
        for i = #state.prompt_queue, 1, -1 do
            local item = state.prompt_queue[i]
            if seen[item] then
                clear_pending_images(item.attachments)
                table.remove(state.prompt_queue, i)
            end
        end
        if edit then
            state.inline_edit = nil
            machine().dispatch(state, "edit_cancel")
        end
        state._on_change()
        flush_prompts()
        vim.schedule(function()
            if not closed then M.render() end
        end)
        return true
    end

    local function undo_changes(buf, floor)
        local count = vim.v.count1
        local seq = undo_sequence(buf)
        while seq > floor and count > 0 do
            local rendered = ui.render_undo[seq]
            -- The render below restores streamed output. Don't reject its
            -- temporary removal as a user edit to protected transcript lines.
            ui.undoing_draft = not ui.undoing_inline
            local ok, err = pcall(function() vim.cmd "silent undo" end)
            ui.undoing_draft = nil
            if not ok then
                ui.undoing_inline = false
                error(err)
            end
            local previous = undo_sequence(buf)
            if previous == seq then break end
            seq = previous
            if not rendered then count = count - 1 end
        end
    end

    local function undo_draft()
        local buf = state.buf
        sync_editability(buf)
        undo_changes(buf, ui.undo_floor)
        state.shadow_lines = nil
        M.render()
        if not draft_has_cursor(buf) then
            local start = draft_range(buf)
            vim.api.nvim_win_set_cursor(0, { start + 1, 0 })
            sync_editability(buf)
        end
    end

    local function can_undo_draft(buf)
        local seq = undo_sequence(buf)
        while ui.render_undo[seq] do
            seq = ui.render_undo[seq]
        end
        return seq > ui.undo_floor
    end

    local function undo_inline_edit(buf)
        local edit = state.inline_edit
        if not edit then return end
        local before_nlines = edit.nlines or #edit.lines
        local floor = edit.undo_floor or ui.undo_floor
        ui.undoing_inline = true
        ui.undo_inline_delta = 0
        undo_changes(buf, floor)
        ui.undoing_inline = false
        state.shadow_lines = nil
        local internal_delta = ui.undo_inline_delta or 0
        ui.undo_inline_delta = nil
        local new_nlines = math.max(0, before_nlines + internal_delta)
        if internal_delta ~= 0 and edit.first and state.draft_bounds and edit.first < state.draft_bounds[1] then
            local ds = state.draft_bounds[1] + internal_delta
            local df = state.draft_bounds[2] + internal_delta
            state.draft_bounds = { math.max(0, ds), math.max(0, df) }
            mark_composer(buf, state.draft_bounds[1])
        end
        if new_nlines < 1 and edit.first then
            pcall(vim.cmd.undojoin)
            state.rendering = true
            local ok = pcall(set_lines, buf, edit.first, edit.first, { "" })
            state.rendering = false
            if not ok then return end
            new_nlines = 1
            if state.draft_bounds and edit.first <= state.draft_bounds[1] then
                local ds = state.draft_bounds[1] + 1
                local df = state.draft_bounds[2] + 1
                state.draft_bounds = { ds, df }
                mark_composer(buf, ds)
            end
        end
        edit.nlines = new_nlines
        if edit.first then edit.lines = vim.api.nvim_buf_get_lines(buf, edit.first, edit.first + new_nlines, false) end
        if edit.block and edit.block.kind == "question" and undo_sequence(buf) <= floor then
            return cancel_inline_edit()
        end
        if edit_restored(edit) then return cancel_inline_edit() end
        state.shadow_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
        M.render()
        local first, last = inline_range()
        if first and last and last > first and vim.api.nvim_get_current_buf() == buf then
            local cur = vim.api.nvim_win_get_cursor(0)
            local row = math.max(first + 1, math.min(last, cur[1]))
            local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
            vim.api.nvim_win_set_cursor(0, { row, math.min(cur[2], #line) })
            sync_editability(buf)
        end
    end

    local function accept_question_block(block, lines, saved_view)
        local record = block and block.record
        local mgr = state._question_manager
        if not record or not mgr then return false end
        if #lines == 0 then lines = { "" } end
        block.lines = lines
        local ok, errors = mgr:accept(record, lines)
        if ok then
            if saved_view and not mgr.active then M.render(saved_view) end
            return true
        end
        if errors then
            local messages = {}
            for _, error in ipairs(errors) do
                messages[#messages + 1] = error.message
            end
            vim.notify("ACP question: " .. table.concat(messages, "; "), vim.log.levels.WARN)
            local first = errors[1]
            local buf = state.buf
            if
                first
                and buf
                and vim.api.nvim_buf_is_valid(buf)
                and vim.api.nvim_get_current_buf() == buf
                and block.first
            then
                local row = block.first + (first.row or 1)
                local count = vim.api.nvim_buf_line_count(buf)
                row = math.max(1, math.min(count, row))
                local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
                local col = line:match "^%s*-%s+%[" and math.min(3, math.max(0, #line - 1)) or #line
                pcall(vim.api.nvim_win_set_cursor, 0, { row, col })
                ui.normal_cursor_row = row
                sync_editability(buf)
            end
        end
        return false
    end

    local function submit_question(block, saved_view)
        local buf = state.buf
        if not block or not buf or not vim.api.nvim_buf_is_valid(buf) or state.rewind_pending then return end
        if not block.first or not block.last then return end
        local lines = vim.api.nvim_buf_get_lines(buf, block.first, block.last, false)
        accept_question_block(block, lines, saved_view)
    end

    local function supports_images()
        local caps = state.agent_capabilities
        return not caps or (caps.promptCapabilities and caps.promptCapabilities.image)
    end

    submit_prompt = function(_, force)
        local buf = state.buf
        if not buf or not vim.api.nvim_buf_is_valid(buf) or state.rewind_pending then return end
        local start, finish = draft_range(buf)
        local lines = vim.api.nvim_buf_get_lines(buf, start, finish, false)
        local text = table.concat(lines, "\n"):gsub("%s+$", "")
        if not text:match "%S" and #state.attachments == 0 then return end
        local attachments = state.attachments
        local interrupt = force and state.turn == "running"
        local saved_view
        local from_draft = false
        if vim.api.nvim_get_current_buf() == buf then
            saved_view = vim.fn.winsaveview()
            from_draft = draft_has_cursor(buf)
        end
        local item = M.submit_message(text, attachments)
        if item then
            if interrupt then M.cancel() end
            clear_draft { keep_cursor = true }
            ui.render_pending = false
            M.render()
            if saved_view and vim.api.nvim_get_current_buf() == buf then
                if from_draft then
                    local count = vim.api.nvim_buf_line_count(buf)
                    local row = math.max(1, math.min(count, saved_view.lnum))
                    local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
                    vim.api.nvim_win_set_cursor(0, { row, math.min(saved_view.col, #line) })
                    local win = vim.api.nvim_get_current_win()
                    vim.api.nvim_win_call(win, function() vim.cmd "normal! zz" end)
                else
                    pcall(vim.fn.winrestview, saved_view)
                end
            end
        end
    end

    submit_inline_edit = function(saved_view)
        local edit = state.inline_edit
        local buf = state.buf
        if not edit or not buf or not vim.api.nvim_buf_is_valid(buf) or state.rewind_pending then return end
        local first, last = inline_range()
        if not first or not last then return end
        local lines = vim.api.nvim_buf_get_lines(buf, first, last, false)
        edit.lines = lines
        edit.nlines = #lines
        if edit.block and edit.block.kind == "question" then
            accept_question_block(edit.block, lines, saved_view)
            return
        end
        local text = table.concat(lines, "\n"):gsub("%s+$", "")
        if edit_restored(edit, text) then return cancel_inline_edit() end
        local attachments = edit.attachments
        local item = edit.queue_item
        if item then
            clear_pending_images(item.attachments)
            if not text:match "%S" and #(attachments or {}) == 0 then
                local index = queue_index(item)
                if index then table.remove(state.prompt_queue, index) end
            else
                item.text = text
                item.attachments = attachments
            end
            state.inline_edit = nil
            machine().dispatch(state, "edit_cancel")
            flush_prompts()
            M.render(saved_view)
            if not saved_view then focus_prompt(false) end
            ui.undo_floor = undo_sequence(buf)
            ui.render_undo = {}
            vim.bo[buf].modified = table.concat(draft_lines(), "\n"):match "%S" ~= nil
            return
        end
        if not text:match "%S" and #(attachments or {}) == 0 then return end
        if state.prompt_in_flight or state.status ~= "ready" or #state.prompt_queue > 0 then
            edit.queued_rewind = true
            if vim.api.nvim_get_mode().mode:match "^[iR]" then vim.cmd "stopinsert" end
            sync_editability(buf)
            vim.notify("ACP: edit queued; will rewind after the current turn and queue finish", vim.log.levels.INFO)
            M.schedule_render()
            return
        end
        edit.queued_rewind = false
        if #(attachments or {}) > 0 and not supports_images() then
            vim.notify("ACP: this harness cannot resend an image prompt", vim.log.levels.WARN)
            return
        end
        local target = edit.block
        M.rewind_from(target, function()
            state.inline_edit = nil
            if M.ask(text, attachments) then
                vim.bo[buf].modified = table.concat(draft_lines(), "\n"):match "%S" ~= nil
            end
        end)
    end

    cancel_inline_edit = function()
        if state.rewind_pending then return end
        local edit = state.inline_edit
        if not edit then return end
        if in_inline_edit(state.buf) and vim.fn.mode(1):match "^[iR]" then vim.cmd "stopinsert" end
        if edit.block and edit.block.kind == "question" and state.buf and vim.api.nvim_buf_is_valid(state.buf) then
            local first, last = inline_range()
            if first and last and last > first then
                edit.block.lines = vim.api.nvim_buf_get_lines(state.buf, first, last, false)
            end
        end
        local was_queued = edit.queue_item ~= nil
        clear_pending_images(edit.attachments)
        state.inline_edit = nil
        machine().dispatch(state, "edit_cancel")
        if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
            M.render()
            ui.undo_floor = undo_sequence(state.buf)
            ui.render_undo = {}
            local draft_text = table.concat(draft_lines(), "\n")
            vim.bo[state.buf].modified = draft_text:match "%S" ~= nil or #state.attachments > 0
        end
        if was_queued then
            flush_prompts()
            if state.buf and vim.api.nvim_buf_is_valid(state.buf) then M.render() end
        end
    end

    local function user_turn_at_cursor() return regions.target(state, vim.api.nvim_win_get_cursor(0)[1], "user") end

    local function last_user_turn()
        for i = #state.transcript.blocks, 1, -1 do
            local block = state.transcript.blocks[i]
            if block.kind == "user" and not H.system_notification(block) then return block end
        end
    end

    local function jump_to_row(row)
        local buf = state.buf
        if not row or not buf or not vim.api.nvim_buf_is_valid(buf) then return false end
        if vim.api.nvim_get_current_buf() ~= buf then return false end
        local count = vim.api.nvim_buf_line_count(buf)
        row = math.max(1, math.min(count, row))
        vim.api.nvim_win_set_cursor(0, { row, 0 })
        ui.normal_cursor_row = row
        sync_editability(buf)
        return true
    end

    local function jump_user(direction)
        if vim.api.nvim_get_current_buf() ~= state.buf then return false end
        local row = vim.api.nvim_win_get_cursor(0)[1]
        local count = #state.regions
        local first, last = 1, count
        if direction < 0 then
            first, last = count, 1
        end
        for i = first, last, direction do
            local region = state.regions[i]
            if region.kind == "user" then
                if (direction < 0 and region.last < row) or (direction > 0 and region.first >= row) then
                    return jump_to_row(region.first + 1)
                end
            end
        end
        return false
    end

    function M.prev_user() return jump_user(-1) end
    function M.next_user() return jump_user(1) end

    local function visible_tool_rows()
        local out = {}
        for _, range in ipairs(state.regions) do
            if range.kind == "tool" or range.kind == "tool_summary" then
                local row = range.first + 1
                local closed_at = vim.fn.foldclosed(row)
                if closed_at == -1 or closed_at == row then out[#out + 1] = row end
            end
        end
        return out
    end

    function M.prev_tool()
        local buf = state.buf
        if not buf or not vim.api.nvim_buf_is_valid(buf) or vim.api.nvim_get_current_buf() ~= buf then return false end
        local row = vim.api.nvim_win_get_cursor(0)[1]
        local targets = visible_tool_rows()
        for i = #targets, 1, -1 do
            if targets[i] < row then return jump_to_row(targets[i]) end
        end
        return false
    end

    function M.next_tool()
        local buf = state.buf
        if not buf or not vim.api.nvim_buf_is_valid(buf) or vim.api.nvim_get_current_buf() ~= buf then return false end
        local row = vim.api.nvim_win_get_cursor(0)[1]
        for _, target in ipairs(visible_tool_rows()) do
            if target > row then return jump_to_row(target) end
        end
        return false
    end

    local function harness_name()
        return state.harness
            or (state.agent_info and state.agent_info.name)
            or (state.cmd and state.cmd[1] and vim.fs.basename(state.cmd[1]))
    end

    -- Child links are fixed before the first window opens, even if the cwd changes later.
    local function desired_buf_name()
        if state.child_uri then return state.child_uri end
        local token = tostring(state.token or "")
        if is_draft() then return "coterie://new/" .. token end
        local prefix = state.read_only and "acp://agent/" or "acp://"
        if H.is_opaque_session_id(token) then
            local root = state.root or state.cwd
            local project = H.slug(root and vim.fs.basename(root) or "", 24)
            if project ~= "" then return prefix .. project .. "-" .. token end
        end
        return prefix .. token
    end

    local function name_buffer()
        local buf = state.buf
        if not buf or not vim.api.nvim_buf_is_valid(buf) then return end
        local desired = desired_buf_name()
        if vim.api.nvim_buf_get_name(buf) == desired then return end
        for attempt = 0, 50 do
            local name = attempt == 0 and desired or ("%s-%d"):format(desired, attempt)
            if pcall(vim.api.nvim_buf_set_name, buf, name) then return end
        end
        vim.notify("ACP: could not name buffer near " .. desired, vim.log.levels.WARN)
    end

    local function save_transcript_snapshot()
        if state.read_only or (state.depth or 0) > 0 or not state.session_id then return transcript_snapshot_name end
        if not handoff.has_context(conversation.blocks(state), H.system_notification) then
            return transcript_snapshot_name
        end
        local ok, name = pcall(conversation.save_transcript, {
            last = M.transcript_text(false),
            full = M.transcript_text(true),
        }, transcript_snapshot_name)
        if ok and type(name) == "string" and name ~= "" then transcript_snapshot_name = name end
        return transcript_snapshot_name
    end

    local function history_entry()
        if state.read_only or (state.depth or 0) > 0 then return nil end
        if not state.session_id then return nil end
        local buf = state.buf
        local buf_name = type(buf) == "number" and vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_get_name(buf)
            or nil
        if buf_name == "" then buf_name = nil end
        return {
            id = state.token,
            sessionId = state.session_id,
            title = state.session_title,
            cwd = state.cwd,
            harness = harness_name(),
            cmd = state.cmd,
            buffer = buf_name,
            name = state.name,
            model = H.option_text(model_option()),
            effort = H.option_text(reasoning_option()),
            usage = state.usage,
            parentAddress = state.parent_address,
            conversation = state.conversation,
            transcript = save_transcript_snapshot(),
            updatedAt = os.time(),
        }
    end

    record_history = function(worker_links)
        local entry = history_entry()
        if not entry then return end
        entry.workerLinks = worker_links
        return history.record(entry)
    end

    function M.add_worker_link(link_or_uri)
        local link = type(link_or_uri) == "string" and { uri = link_or_uri } or link_or_uri
        local transcript = state.transcript
        local links = transcript.pending_worker_links or {}
        links[#links + 1] = link
        if state.prompt_in_flight then transcript.pending_worker_links = links end
        transcript.blocks = agents.restore_worker_links(transcript.blocks, links, H.system_notification, true)
        record_history(agents.worker_links(transcript.blocks))
        M.schedule_render()
    end

    function M.update_worker_link(uri, patch)
        if type(uri) ~= "string" or uri == "" or type(patch) ~= "table" then return end
        local changed = false
        for _, block in ipairs(state.transcript.blocks) do
            if block.worker_link and block.worker_link.uri == uri then
                for _, key in ipairs { "name", "harness", "model", "effort" } do
                    local value = patch[key]
                    if type(value) == "string" and value ~= "" and block.worker_link[key] ~= value then
                        block.worker_link[key] = value
                        changed = true
                    end
                end
            end
        end
        if changed then
            record_history(agents.worker_links(state.transcript.blocks))
            M.schedule_render()
        end
    end

    ensure_buffer = function()
        if closed then return state.buf end
        if state.buf and vim.api.nvim_buf_is_valid(state.buf) and ui.buf_ready == state.buf then return state.buf end
        local buf = state.buf
        if not buf or not vim.api.nvim_buf_is_valid(buf) then
            buf = vim.api.nvim_create_buf(not state.read_only, true)
        end
        local keep_name = ui.adopt_existing_buf == true and vim.api.nvim_buf_get_name(buf) ~= ""
        state.verbosity = config.verbosity()
        state.show_diffs = config.show_edit_diffs()
        vim.b[buf].acp_session = true
        vim.b[buf].matchparen_timeout = 1
        vim.b[buf].matchparen_insert_timeout = 1
        vim.bo[buf].buftype = "acwrite"
        vim.bo[buf].bufhidden = state.read_only and "wipe" or "hide"
        if state.read_only then vim.bo[buf].buflisted = false end
        vim.bo[buf].swapfile = false
        vim.bo[buf].filetype = "markdown"
        vim.bo[buf].autocomplete = false
        local completion_kind
        vim.bo[buf].completefunc = function(findstart, base)
            if findstart == 1 then
                local start, kind = completion_target(buf)
                completion_kind = kind
                return start
            end
            local kind = completion_kind
            if vim.startswith(base, "/") then
                kind = "slash"
            elseif vim.startswith(base, "@@") or vim.startswith(base, "acp") then
                kind = "thread"
            end
            if kind == "thread" then
                local query = base
                if vim.startswith(query, "@@") then
                    query = query:sub(3)
                elseif vim.startswith(query, "acp") then
                    query = query:gsub("^acp:?/?/?", "")
                end
                local cur_uri = vim.api.nvim_buf_get_name(buf)
                if not cur_uri:match "^acp://%S+$" then cur_uri = agents.buffer_name(M.agent_info()) end
                local items = registry().complete_thread(query, {
                    current_uri = cur_uri,
                    current_token = state.token,
                    cwd = state.cwd,
                })
                return { words = items, refresh = "always" }
            end
            local items = state.slash_items
            if base ~= "" then
                local completeopt = vim.opt_local.completeopt:get()
                if type(completeopt) == "table" and vim.list_contains(completeopt, "fuzzy") then
                    items = vim.fn.matchfuzzy(items, base, { key = "word", matchseq = 1 })
                else
                    items = vim.tbl_filter(function(item) return vim.startswith(item.word, base) end, items)
                end
            end
            return { words = items, refresh = "always" }
        end
        local opts = { buffer = buf, nowait = true, silent = true }
        local expr = vim.tbl_extend("force", opts, { expr = true })
        vim.keymap.set("i", "<C-n>", function()
            -- User completion can replace the whole slash or thread token, including punctuation.
            local start = vim.fn.complete_info({ "mode" }).mode == "" and completion_target(buf) >= 0
            return start and "<C-x><C-u>" or "<C-n>"
        end, vim.tbl_extend(
            "force",
            expr,
            { desc = "acp: complete slash command, thread, or advance completion" }
        ))
        local function in_draft() return draft_has_cursor(buf) end
        local function begin_edit_at_cursor()
            local queued = queued_at_cursor()
            if queued then return edit_queued(queued) end
            return M.edit_turn(user_turn_at_cursor())
        end
        local function edit_at_cursor()
            if begin_edit_at_cursor() and vim.fn.mode() ~= "i" then vim.cmd "startinsert" end
        end
        M.edit_at_cursor = edit_at_cursor
        M.rewind_at_cursor = function()
            local target = user_turn_at_cursor()
            if not target and in_draft() then target = last_user_turn() end
            M.rewind_from(target)
        end
        M.cancel_edit = function()
            if state.inline_edit then
                cancel_inline_edit()
                return
            end
            if state.rewind_pending then return end
            clear_draft()
        end
        vim.keymap.set("n", "<Plug>(acp-edit-turn)", edit_at_cursor, opts)
        vim.keymap.set({ "n", "i" }, "<Plug>(acp-send-inline)", submit_inline_edit, opts)
        vim.keymap.set({ "n", "i" }, "<Plug>(acp-cancel-edit)", function()
            if vim.fn.mode(1):match "^[iR]" then vim.cmd "stopinsert" end
            M.cancel_edit()
        end, opts)
        vim.keymap.set("n", "<Plug>(acp-rewind)", function() M.rewind_at_cursor() end, opts)
        vim.keymap.set("n", "<Plug>(acp-focus-draft)", function() M.focus_draft() end, opts)
        vim.keymap.set("n", "<Plug>(acp-prev-user)", function() M.prev_user() end, opts)
        vim.keymap.set("n", "<Plug>(acp-next-user)", function() M.next_user() end, opts)
        vim.keymap.set("n", "<Plug>(acp-prev-tool)", function() M.prev_tool() end, opts)
        vim.keymap.set("n", "<Plug>(acp-next-tool)", function() M.next_tool() end, opts)
        vim.keymap.set(
            "n",
            "[[",
            "<Plug>(acp-prev-user)",
            vim.tbl_extend("force", opts, {
                desc = "acp: previous sent message",
            })
        )
        vim.keymap.set(
            "n",
            "]]",
            "<Plug>(acp-next-user)",
            vim.tbl_extend("force", opts, {
                desc = "acp: next sent message",
            })
        )
        vim.keymap.set("n", "<Plug>(acp-toggle-diffs)", function()
            local enabled = M.toggle_diffs()
            vim.notify("ACP: edit diffs " .. (enabled and "on" or "off"), vim.log.levels.INFO)
        end, opts)
        vim.keymap.set("n", "<Plug>(acp-recall-queued)", function() recall_queued(queued_at_cursor()) end, opts)
        -- Plugin renders add undo entries; skip them so u undoes draft/inline edits and stays native elsewhere.
        vim.keymap.set("n", "u", function()
            if state.rewind_pending then return end
            if in_inline_edit(buf) then
                undo_inline_edit(buf)
                return
            end
            if state.inline_edit then
                vim.notify("ACP: finish the current edit first (C-c or :Coterie cancel-edit)", vim.log.levels.WARN)
                return
            end
            if in_draft() then
                if can_undo_draft(buf) then undo_draft() end
                return
            end
            vim.api.nvim_feedkeys("u", "n", false)
        end, vim.tbl_extend("force", opts, { desc = "acp: undo draft or inline edit, or native undo" }))
        -- Fold toggles fire no autocmd, so refresh inline image placements
        -- after the native command runs (deferred via schedule_inline_refresh).
        for _, key in ipairs { "za", "zA", "zo", "zO", "zc", "zC", "zv", "zm", "zM", "zr", "zR", "zx", "zX" } do
            vim.keymap.set("n", key, function()
                local count = vim.v.count > 0 and tostring(vim.v.count) or ""
                vim.api.nvim_feedkeys(count .. key, "n", false)
                schedule_inline_refresh()
            end, vim.tbl_extend("force", opts, { desc = "acp: fold, refresh images" }))
        end
        vim.keymap.set({ "n", "i" }, "<Plug>(acp-send)", submit_prompt, opts)
        vim.keymap.set("i", "<CR>", function()
            if vim.fn.pumvisible() == 1 then
                return vim.fn.complete_info({ "selected" }).selected < 0 and "<C-n><C-y>" or "<C-y>"
            end
            return "<CR>"
        end, vim.tbl_extend("force", expr, { desc = "acp: accept completion or insert a newline" }))
        vim.keymap.set({ "n", "i" }, "<Plug>(acp-paste-image)", function() M.paste_image() end, opts)
        vim.keymap.set({ "n", "i" }, "<Plug>(acp-paste-clipboard)", function() M.paste_clipboard() end, opts)
        for _, key in ipairs { "p", "P" } do
            vim.keymap.set("n", key, function()
                if
                    vim.v.register ~= "+"
                    or (not in_draft() and not in_inline_edit(buf) and queued_item_at_cursor() == nil)
                    or state.read_only
                    or state.rewind_pending
                then
                    return key
                end
                return M.paste_image() and "" or key
            end, vim.tbl_extend(
                "force",
                opts,
                { expr = true, desc = "acp: attach clipboard image or paste" }
            ))
        end
        vim.keymap.set(
            "n",
            "K",
            function() M.preview_under_cursor() end,
            vim.tbl_extend("force", opts, { desc = "acp: preview message, tool result, diff or image" })
        )
        vim.keymap.set({ "n", "i" }, "<Plug>(acp-remove-image)", function()
            local row = pending_card_under_cursor()
            if row and remove_attachment(row.att) then M.render() end
        end, opts)
        for _, key in ipairs { "x", "dd" } do
            vim.keymap.set("n", key, function()
                local card_row = pending_card_under_cursor()
                if card_row then
                    if remove_attachment(card_row.att) then
                        vim.schedule(function()
                            if not closed then M.render() end
                        end)
                    end
                    return ""
                end
                local card = card_row_under_cursor(ui.image_cards)
                if card then
                    local edit = state.inline_edit
                    local item = card.queue_item
                    local block = card.edit_block
                    local removed_att
                    if item then
                        if edit and edit.queue_item == item then
                            local attachments = edit.attachments or {}
                            for i, att in ipairs(attachments) do
                                if att == card.att then
                                    removed_att = table.remove(attachments, i)
                                    break
                                end
                            end
                            if not removed_att then
                                for i, att in ipairs(item.attachments or {}) do
                                    if att == card.att then
                                        if attachments[i] then removed_att = table.remove(attachments, i) end
                                        break
                                    end
                                end
                            end
                            if removed_att then
                                drop_pending_image(card.att)
                                if removed_att ~= card.att then drop_pending_image(removed_att) end
                                edit.attachments = attachments
                                edit.attachments_changed = true
                            end
                        else
                            for i, att in ipairs(item.attachments or {}) do
                                if att == card.att then
                                    removed_att = table.remove(item.attachments, i)
                                    drop_pending_image(att)
                                    break
                                end
                            end
                            if
                                removed_att
                                and not tostring(item.text or ""):match "%S"
                                and #(item.attachments or {}) == 0
                            then
                                local index = queue_index(item)
                                if index then table.remove(state.prompt_queue, index) end
                            end
                        end
                    elseif block and edit and edit.block == block then
                        local attachments = edit.attachments or {}
                        for i, att in ipairs(attachments) do
                            if att == card.att then
                                removed_att = table.remove(attachments, i)
                                drop_pending_image(removed_att)
                                edit.attachments = attachments
                                edit.attachments_changed = true
                                break
                            end
                        end
                    end
                    if removed_att then
                        vim.schedule(function()
                            if not closed then M.render() end
                        end)
                        return ""
                    end
                end
                return key
            end, vim.tbl_extend("force", expr, { desc = "acp: remove pending or queued image" }))
        end
        for _, key in ipairs { "x", "d" } do
            vim.keymap.set("x", key, function()
                if delete_queued_selection() then return "<Esc>" end
                return key
            end, vim.tbl_extend("force", expr, { desc = "acp: delete selected queued message" }))
        end
        vim.keymap.set(
            { "n", "i" },
            "<C-c>",
            function()
                if ui.preview and ui.preview.win and vim.api.nvim_win_is_valid(ui.preview.win) then
                    close_preview()
                    return
                end
                local question_mgr = state._question_manager
                local active_question = question_mgr and question_mgr.active
                local editing_question = state.inline_edit
                    and state.inline_edit.block
                    and state.inline_edit.block.kind == "question"
                if state.inline_edit and not (editing_question and active_question) then
                    cancel_inline_edit()
                elseif question_mgr and active_question then
                    question_mgr:cancel_active()
                elseif state.handoff then
                    M.cancel_handoff()
                elseif state.prompt_in_flight then
                    M.cancel()
                end
                if vim.fn.mode(1):match "^[iR]" then vim.cmd "stopinsert" end
            end,
            vim.tbl_extend("force", opts, { desc = "acp: close preview, leave edit/question mode, or interrupt turn" })
        )
        vim.keymap.set({ "n", "i" }, "<Plug>(acp-cycle-reasoning)", function() M.cycle_reasoning(1) end, opts)
        vim.keymap.set({ "n", "i" }, "<Plug>(acp-cycle-reasoning-prev)", function() M.cycle_reasoning(-1) end, opts)
        vim.keymap.set("n", "<Plug>(acp-pick-reasoning)", function() M.set_reasoning() end, opts)
        vim.keymap.set("i", "<Plug>(acp-remove-last-image)", function()
            local att = state.attachments[#state.attachments]
            if att and remove_attachment(att) then M.render() end
        end, opts)
        for _, key in ipairs { "<BS>", "<C-H>", "<C-W>", "<C-U>" } do
            vim.keymap.set("i", key, function()
                if pending_card_under_cursor() and (key == "<BS>" or key == "<C-H>") then
                    return "<Plug>(acp-remove-image)"
                end
                local cur = vim.api.nvim_win_get_cursor(0)
                if in_inline_edit(buf) then
                    local first = inline_range()
                    if first and cur[1] == first + 1 and cur[2] == 0 then return "" end
                    return key
                end
                local region = regions.at(state, cur[1])
                if region and region.first + 1 == cur[1] and cur[2] == 0 then return "" end
                local start = draft_range(buf)
                if cur[1] == start + 1 and cur[2] == 0 and in_draft() then
                    if #state.attachments > 0 and (key == "<BS>" or key == "<C-H>") then
                        return "<Plug>(acp-remove-last-image)"
                    end
                    return ""
                end
                return key
            end, expr)
        end
        state.buf = buf
        ui.buf_ready = buf
        state._fold_sig = nil
        if not keep_name then name_buffer() end
        mark_composer(buf, 0)
        setup_buffer_events(buf)
        if state.session_id then record_history() end
        return buf
    end

    focus_prompt = function(insert)
        local buf = ensure_buffer()
        local win = host_window()
        if not win then
            if vim.api.nvim_get_current_buf() == buf then
                win = vim.api.nvim_get_current_win()
            else
                return
            end
        end
        vim.api.nvim_set_current_win(win)
        local _, target = ensure_draft(buf)
        local text = vim.api.nvim_buf_get_lines(buf, target - 1, target, false)[1] or ""
        vim.api.nvim_win_set_cursor(win, { target, #text })
        ui.normal_cursor_row = target
        sync_editability(buf)
        if insert ~= false and vim.fn.mode() ~= "i" then vim.cmd "startinsert!" end
    end

    local function show_buffer()
        if closed then return nil end
        local buf = ensure_buffer()
        local wins = vim.fn.win_findbuf(buf)
        if wins[1] then
            state.host_win = wins[1]
            for _, win in ipairs(wins) do
                buffer_view().setup_window(win)
            end
            return wins[1]
        end
        if #vim.api.nvim_list_uis() == 0 then return nil end
        local win = fallback_main_window()
        vim.api.nvim_win_set_buf(win, buf)
        buffer_view().setup_window(win)
        state.host_win = win
        return win
    end

    viewport_size = function()
        local win = host_window()
        if win then
            local ok, info = pcall(vim.fn.getwininfo, win)
            if ok and info and info[1] then return math.max(1, info[1].width - info[1].textoff), info[1].height end
            return vim.api.nvim_win_get_width(win), vim.api.nvim_win_get_height(win)
        end
        return math.max(40, vim.o.columns), vim.o.lines
    end

    local function has_inline_images()
        return #(state.pending_rows or {}) > 0 or #(ui.image_cards or {}) > 0 or next(ui.drawn_images or {}) ~= nil
    end

    refresh_inline_images = function()
        if not has_inline_images() then return end
        local rows = {}
        for _, row in ipairs(state.pending_rows or {}) do
            if row.card then rows[#rows + 1] = row end
        end
        for _, row in ipairs(ui.image_cards or {}) do
            rows[#rows + 1] = row
        end
        local active = {}
        for _, row in ipairs(rows) do
            active[row.att] = row
        end
        for att in pairs(ui.drawn_images or {}) do
            if not active[att] then drop_pending_image(att) end
        end
        ui.drawn_images = active
        if not state.buf or not vim.api.nvim_buf_is_valid(state.buf) then
            for _, row in ipairs(rows) do
                drop_pending_image(row.att)
            end
            return
        end
        local windows = {}
        for _, win in ipairs(vim.api.nvim_tabpage_list_wins(vim.api.nvim_get_current_tabpage())) do
            if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == state.buf then
                local info = vim.fn.getwininfo(win)[1] or {}
                local w0, wlast = vim.api.nvim_win_call(win, function() return vim.fn.line "w0", vim.fn.line "w$" end)
                local wpos = vim.api.nvim_win_get_position(win)
                windows[#windows + 1] = {
                    win = win,
                    width = info.width or 0,
                    height = info.height or vim.api.nvim_win_get_height(win),
                    textoff = info.textoff or 0,
                    avail = math.max(1, (info.width or vim.api.nvim_win_get_width(win)) - (info.textoff or 0)),
                    w0 = w0,
                    wlast = wlast,
                    pos = { wpos[1] or 0, wpos[2] or 0 },
                }
            end
        end
        if #windows == 0 then
            for _, row in ipairs(rows) do
                drop_pending_image(row.att)
            end
            return
        end
        -- Inline placements paint over floating previews (and their borders)
        -- in some terminals regardless of zindex, so suppress any placement
        -- overlapping an open preview; it returns when the preview closes.
        local preview_rect
        if ui.preview and ui.preview.win and vim.api.nvim_win_is_valid(ui.preview.win) then
            local pwin = ui.preview.win
            local ppos = vim.api.nvim_win_get_position(pwin)
            local pborder = vim.api.nvim_win_get_config(pwin).border
            local extra = (
                pborder ~= nil
                and pborder ~= "none"
                and pborder ~= ""
                and not (type(pborder) == "table" and #pborder == 0)
            )
                    and 2
                or 0
            preview_rect = {
                top = (ppos[1] or 0) + 1,
                left = (ppos[2] or 0) + 1,
                bottom = (ppos[1] or 0) + vim.api.nvim_win_get_height(pwin) + extra,
                right = (ppos[2] or 0) + vim.api.nvim_win_get_width(pwin) + extra,
            }
        end
        local retry = false
        for _, row in ipairs(rows) do
            local att = row.att
            local raw = image_png_raw(att)
            local img_w, img_h
            if raw then
                img_w, img_h = images.png_dimensions(raw)
            end
            local wanted = {}
            for _, meta in ipairs(windows) do
                local line = row.line
                local ch = row.height
                local cw = row.width or 0
                local visible_top = line and math.max(line, meta.w0)
                local visible_bottom = line and math.min(line + ch - 1, meta.wlast)
                local visible_h = visible_top and visible_bottom and (visible_bottom - visible_top + 1) or 0
                -- A card inside a closed fold (e.g. a tool image at low
                -- verbosity) has no screen rows of its own: screenpos()
                -- maps it to the fold header, painting over the summary.
                local folded = visible_h >= 1
                    and vim.api.nvim_win_call(meta.win, function() return vim.fn.foldclosed(visible_top) end) ~= -1
                if
                    line
                    and cw >= 1
                    and ch >= 1
                    and visible_h >= 1
                    and not folded
                    and (row.x or 0) + cw + 2 <= meta.avail
                then
                    local pos = vim.fn.screenpos(meta.win, visible_top, 1)
                    if pos and pos.row and pos.row > 0 then
                        local opts = {
                            row = pos.row,
                            col = pos.col + (row.x or 0) + 1,
                            width = cw,
                            height = visible_h,
                            zindex = -1,
                        }
                        -- Crop the source rows that scrolled out of the window.
                        local cut_top = visible_top - line
                        local cut_bottom = (line + ch - 1) - visible_bottom
                        if (cut_top > 0 or cut_bottom > 0) and img_w and img_h then
                            local y = math.floor(img_h * cut_top / ch)
                            local y_end = img_h - math.floor(img_h * cut_bottom / ch)
                            if y >= img_h then y = img_h - 1 end
                            if y_end <= y then y_end = math.min(img_h, y + 1) end
                            opts.crop = { x = 0, y = y, width = img_w, height = y_end - y }
                        end
                        local overlaps_preview = preview_rect
                            and opts.row <= preview_rect.bottom
                            and opts.row + opts.height - 1 >= preview_rect.top
                            and opts.col <= preview_rect.right
                            and opts.col + opts.width - 1 >= preview_rect.left
                        if not overlaps_preview then wanted[meta.win] = opts end
                    else
                        retry = true
                    end
                end
            end
            local handle = att._img_handle
            local ids = att._img_ids
            if ids then
                local sigs = att._img_sigs
                for win, id in pairs(ids) do
                    if not wanted[win] then
                        placements.remove(handle, id)
                        ids[win] = nil
                        if sigs then sigs[win] = nil end
                    end
                end
                if next(ids) == nil then
                    if handle then placements.delete(handle) end
                    att._img_handle = nil
                    att._img_ids = nil
                    att._img_sigs = nil
                    handle = nil
                elseif sigs and next(sigs) == nil then
                    att._img_sigs = nil
                end
            end
            if next(wanted) then
                if not raw then
                    ensure_png_async(att)
                    drop_pending_image(att)
                else
                    if not handle or handle.png ~= raw then
                        if handle then placements.delete(handle) end
                        handle = placements.new(raw)
                        att._img_handle = handle
                        att._img_ids = {}
                        att._img_sigs = {}
                    end
                    if handle then
                        att._img_ids = att._img_ids or {}
                        att._img_sigs = att._img_sigs or {}
                        for win, opts in pairs(wanted) do
                            local key = image_opts_sig(opts)
                            local id = att._img_ids[win]
                            if id and att._img_sigs[win] ~= key then
                                local updated = placements.place(handle, opts, id)
                                if updated then
                                    att._img_sigs[win] = key
                                else
                                    placements.remove(handle, id)
                                    att._img_ids[win] = nil
                                    att._img_sigs[win] = nil
                                    id = nil
                                end
                            end
                            if not id then
                                local new_id = placements.place(handle, opts)
                                if new_id then
                                    att._img_ids[win] = new_id
                                    att._img_sigs[win] = key
                                end
                            end
                        end
                    end
                end
            end
        end
        if retry then schedule_inline_refresh() end
    end

    schedule_inline_refresh = function()
        if not has_inline_images() or ui.image_refresh_pending then return end
        ui.image_refresh_pending = true
        vim.defer_fn(function()
            ui.image_refresh_pending = false
            refresh_inline_images()
        end, 30)
    end

    schedule_inline_refresh_after_redraw = function()
        if not has_inline_images() or ui.image_refresh_after_redraw_pending then return end
        ui.image_refresh_after_redraw_pending = true
        vim.schedule(function()
            ui.image_refresh_after_redraw_pending = false
            if not closed then refresh_inline_images() end
        end)
    end

    local function custom_inbox_title()
        local ok, inbox = pcall(require, "acp.inbox")
        if not ok or type(inbox) ~= "table" or type(inbox.custom_title) ~= "function" then return nil end
        return inbox.custom_title {
            id = state.token,
            harness = state.harness,
            session_id = state.session_id,
        }
    end

    local function winbar_info(width)
        local queued = #state.prompt_queue
        local steered = steering.count(state.prompt_queue)
        local model = model_display()
        local agent_name = not state.read_only and state.name or nil
        local title = custom_inbox_title() or state.session_title
        if title and agent_name and title == agent_name then title = nil end
        return {
            turn = state.turn,
            agent_name = agent_name,
            title = title,
            agent_count = ui.agent_count,
            queued = queued,
            steer = steered,
            harness = harness_name(),
            model = model,
            model_short = model and (model:match ".*/%s*(.+)$" or model),
            effort = effort_display(),
            session_id = history.short_id(state.session_id),
            read_only = state.read_only,
            width = width,
        }
    end

    local function render_lines()
        return render().render_lines {
            state = state,
            viewport_size = viewport_size,
            preview_cells = preview_cells_for,
            layout_card_group = H.layout_card_group,
            resolve_markdown_image = resolve_markdown_image,
            tool_images = H.tool_images,
            verbosity = state.verbosity,
            tool_run_summary = tool_run_summary,
            one_line = H.one_line,
            tool_line = tool_line,
            tool_diff_block = tool_diff_block,
            short_session_id = H.short_session_id,
            system_notification = H.system_notification,
        }
    end

    local function sync_image_rows(buf)
        local _, finish = draft_range(buf)
        for _, row in ipairs(state.pending_rows) do
            row.top = finish + row.offset + 1
            row.line = row.top + (row.card and 1 or 0)
        end
    end

    sync_rule = function(buf)
        vim.api.nvim_buf_clear_namespace(buf, NS_RULE, 0, -1)
        local line_count = vim.api.nvim_buf_line_count(buf)
        local function line_is_blank(row)
            if row < 0 or row >= line_count then return false end
            local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
            return not line:match "%S"
        end
        local sep_row = ui.separator and ui.separator.first
        if sep_row and (sep_row < 0 or sep_row >= line_count) then sep_row = nil end
        local text
        local question_mgr = state._question_manager
        local active_question = question_mgr and question_mgr.active
        local show_dots = sep_row and ui.activity_timer and not state.loading and not active_question
        if show_dots then
            if state.handoff then
                show_dots = false
            else
                for _, block in ipairs(state.transcript.blocks) do
                    if (block.kind == "compaction" or block.kind == "handoff") and block.status == "in_progress" then
                        show_dots = false
                        break
                    end
                end
            end
        end
        if show_dots then text = DOT_FRAMES[ui.activity_frame % #DOT_FRAMES + 1] end

        local marker
        local marker_row, marker_mode
        local marker_range
        local edit = state.inline_edit
        local rewinding = state.rewind_pending or state.editor == "rewinding"
        local function range_for(target)
            if not target then return nil end
            for _, range in ipairs(state.regions or {}) do
                if range.target == target then return range end
            end
        end
        if rewinding then
            marker = "[Rewinding]"
            marker_range = range_for(state.rewind_pending and state.rewind_pending.target)
        elseif edit and edit.block and edit.block.kind == "question" then
            marker = "[Answering]"
            marker_range = edit.range or range_for(edit.block)
        elseif edit and (edit.queue_item or (edit.block and edit.block.kind == "user")) then
            marker = "[Editing]"
            marker_range = edit.range or range_for(edit.block or edit.queue_item)
        elseif active_question and active_question.block then
            marker = "[Question]"
            local waiting = question_mgr and question_mgr.queue and #question_mgr.queue or 0
            if waiting > 0 then marker = marker .. " (+" .. waiting .. ")" end
            marker_range = range_for(active_question.block)
        end
        if marker then
            if marker_range then
                local first, last = marker_range.first, marker_range.last
                for i = (marker_range.index or 0) + 1, #(state.regions or {}) do
                    local next_range = state.regions[i]
                    if next_range and (next_range.kind == "attachment" or next_range.kind == "cards") then
                        last = next_range.last
                    else
                        break
                    end
                end
                local above = first - 1
                local below = last
                if line_is_blank(above) then
                    marker_row, marker_mode = above, "overlay"
                elseif line_is_blank(below) then
                    marker_row, marker_mode = below, "overlay"
                elseif last > first then
                    marker_row, marker_mode = last - 1, "eol"
                elseif first >= 0 and first < line_count then
                    marker_row, marker_mode = first, "eol"
                end
            elseif sep_row then
                marker_row, marker_mode = sep_row, "overlay"
            end
        end
        if marker then
            winbar().ensure_mode_hl()
            if marker_mode == "eol" then
                vim.api.nvim_buf_set_extmark(buf, NS_RULE, marker_row, 0, {
                    virt_text = { { " " .. marker, "AcpWinbarMode" } },
                    virt_text_pos = "eol",
                })
            elseif marker_row == sep_row and text then
                vim.api.nvim_buf_set_extmark(buf, NS_RULE, marker_row, 0, {
                    virt_text = { { text, "AcpHint" }, { "  " .. marker, "AcpWinbarMode" } },
                    virt_text_pos = "overlay",
                })
                text = nil
            else
                vim.api.nvim_buf_set_extmark(buf, NS_RULE, marker_row, 0, {
                    virt_text = { { marker, "AcpWinbarMode" } },
                    virt_text_pos = "overlay",
                })
            end
        end
        if text and sep_row then
            vim.api.nvim_buf_set_extmark(buf, NS_RULE, sep_row, 0, {
                virt_text = { { text, "AcpHint" } },
                virt_text_pos = "overlay",
            })
        end
    end

    sync_winbar = function(buf)
        for _, win in ipairs(vim.fn.win_findbuf(buf)) do
            if vim.api.nvim_win_is_valid(win) then
                local rendered = winbar().render(winbar_info(vim.api.nvim_win_get_width(win)))
                local opts = vim.wo[win][0]
                if opts.winbar ~= rendered then opts.winbar = rendered end
            end
        end
    end

    function M.sync_winbar()
        if state.buf and vim.api.nvim_buf_is_valid(state.buf) then sync_winbar(state.buf) end
    end

    function M.set_agent_summary(count)
        if ui.agent_count == count then return end
        ui.agent_count = count
        if state.buf and vim.api.nvim_buf_is_valid(state.buf) then sync_winbar(state.buf) end
    end

    local function patch_lines(buf, first, last, lines, before_write)
        local old = vim.api.nvim_buf_get_lines(buf, first, last, false)
        local prefix, suffix = 0, 0
        while prefix < #old and old[prefix + 1] == lines[prefix + 1] do
            prefix = prefix + 1
        end
        if prefix == #old and prefix == #lines then return end
        while suffix < math.min(#old, #lines) - prefix and old[#old - suffix] == lines[#lines - suffix] do
            suffix = suffix + 1
        end
        before_write()
        local replacement = vim.list_slice(lines, prefix + 1, #lines - suffix)
        set_lines(buf, first + prefix, last - suffix, replacement)
        return first + prefix
    end

    local function render_transcript(buf, parts, queue_parts, before_write)
        local lines, ranges = {}, {}
        ui.image_cards = {}
        ui.stream = nil
        ui.separator = nil
        local edit = state.inline_edit
        local function add(kind, target, first)
            local range = { kind = kind, target = target, first = first, last = #lines, index = #ranges + 1 }
            ranges[range.index] = range
            if edit and target and (target == edit.block or target == edit.queue_item) then
                edit.first, edit.nlines, edit.range = first, #lines - first, range
            end
            return range
        end
        local tail = parts[#parts]
        local function append(part)
            if part.gap and #lines > 0 then lines[#lines + 1] = "" end
            local first = #lines
            vim.list_extend(lines, part.lines or vim.split(part.text, "\n", { plain = true }))
            local key = part.key
            local kind = type(key) == "table" and key.kind
            if part.message then
                add("message", part.message, first).fold = key == "compaction" or key == "handoff"
            elseif part.cards or key == "attachment" then
                local cards = part.cards or {}
                add(key == "attachment" and not part.queue and "attachment" or "cards", cards, first)
                for _, card in ipairs(cards) do
                    card.card = true
                    ui.image_cards[#ui.image_cards + 1] = card
                end
            elseif part.queue then
                add("queue", key, first)
            elseif kind == "user" or kind == "question" or kind == "tool" or kind == "tool_summary" then
                add(kind, key, first)
            elseif part == tail and type(key) == "table" and key.type == "text" then
                ui.stream = add("stream", key, first)
            end
        end
        local tail_message = tail and tail.message
        local tail_indicator = tail_message and tail_message.kind == "indicator" and not tail_message.switch
        for _, part in ipairs(parts) do
            append(part)
        end
        if #lines > 0 and not tail_indicator then
            lines[#lines + 1] = ""
            ui.separator = add("separator", nil, #lines - 1)
        end
        for _, part in ipairs(queue_parts or {}) do
            append(part)
        end
        local last_fold = regions.set_folds(buf, ranges, state)
        local start = draft_range(buf)
        local first_changed = patch_lines(buf, 0, start, lines, before_write)
        highlight_comment_lines(buf, 0, #lines)
        regions.refresh_folds(buf, first_changed, last_fold, ui.fold_refresh_pending)
        ui.fold_refresh_pending = nil
        mark_composer(buf, #lines)
        regions.replace(state, ranges)
    end

    local function render_cards(buf, pending_lines, pending_entries, before_write)
        local draft_start, finish = draft_range(buf)
        if #pending_lines > 0 then
            local draft_text = table.concat(vim.api.nvim_buf_get_lines(buf, draft_start, finish, false), "\n")
            if render().needs_attachment_gap(draft_text) then
                table.insert(pending_lines, 1, "")
                for _, row in ipairs(pending_entries) do
                    row.offset = row.offset + 1
                end
            end
        end
        local cards_changed = not vim.deep_equal(pending_lines, vim.api.nvim_buf_get_lines(buf, finish, -1, false))
        if cards_changed then
            before_write()
            set_lines(buf, finish, -1, pending_lines)
        end
        if #pending_lines > 0 and (cards_changed or not state.card_mark) then
            state.card_mark = vim.api.nvim_buf_set_extmark(buf, NS_REGION, finish, 0, { id = state.card_mark })
        elseif #pending_lines == 0 and state.card_mark then
            vim.api.nvim_buf_del_extmark(buf, NS_REGION, state.card_mark)
            state.card_mark = nil
        end
        state.pending_rows = pending_entries
    end

    local function capture_cursor_anchors(buf)
        local anchors, views = {}, {}
        local draft_start, draft_finish = draft_range(buf)
        local edit_first, edit_last = inline_range()
        local function anchor_for_row(row, col)
            if row > draft_start and row <= draft_finish then
                return { kind = "draft", offset = row - (draft_start + 1), col = col }
            elseif state.inline_edit and edit_first and row >= edit_first + 1 and row <= edit_last then
                return { kind = "inline", offset = row - (edit_first + 1), col = col }
            end
            local range = regions.at(state, row)
            if not range then
                for _, candidate in ipairs(state.regions) do
                    if row < candidate.first + 1 then
                        range = candidate
                        break
                    end
                end
                if not range then return nil end
            end
            local ordinal = 0
            for _, candidate in ipairs(state.regions) do
                if candidate.kind == range.kind then
                    ordinal = ordinal + 1
                    if candidate == range then break end
                end
            end
            return {
                kind = "region",
                range_kind = range.kind,
                target = range.target,
                offset = row - (range.first + 1),
                col = col,
                ordinal = ordinal,
            }
        end
        for _, win in ipairs(vim.fn.win_findbuf(buf)) do
            if vim.api.nvim_win_is_valid(win) then
                local ok, cur = pcall(vim.api.nvim_win_get_cursor, win)
                if ok and type(cur) == "table" then
                    local anchor = anchor_for_row(cur[1], cur[2])
                    if anchor then anchors[win] = anchor end
                end
                local ok_view, view = pcall(
                    vim.api.nvim_win_call,
                    win,
                    function() return { topline = vim.fn.winsaveview().topline, wlast = vim.fn.line "w$" } end
                )
                if ok_view and type(view) == "table" and view.topline then
                    local total = vim.api.nvim_buf_line_count(buf)
                    local from_end, rows_below
                    if view.wlast >= total then
                        from_end = total - view.topline
                        local ok_pos, top_row, last_row = pcall(function()
                            local last_line = vim.api.nvim_buf_get_lines(buf, total - 1, total, false)[1] or ""
                            return vim.fn.screenpos(win, view.topline, 1).row,
                                vim.fn.screenpos(win, total, math.max(1, #last_line)).row
                        end)
                        if ok_pos and top_row and top_row > 0 and last_row and last_row > 0 then
                            rows_below = math.max(0, (top_row - 1 + vim.api.nvim_win_get_height(win)) - last_row)
                        end
                    end
                    local anchor = anchor_for_row(view.topline, 0)
                    local topline_text
                    if anchor and anchor.kind == "region" then
                        topline_text = vim.api.nvim_buf_get_lines(buf, view.topline - 1, view.topline, false)[1]
                    end
                    -- Until a first render has built ranges (a fresh or
                    -- :restart-adopted placeholder buffer, where the
                    -- composer sits at row 0 and every row classifies as
                    -- draft), a topline anchor is meaningless: it resolves
                    -- to the new draft at the buffer end and pins the last
                    -- line at the top of the window. Skip the view anchor
                    -- then; the cursor anchor still lands in the draft and
                    -- Neovim scrolls minimally to show it.
                    if #state.regions > 0 and (anchor or from_end) then
                        views[win] = {
                            anchor = anchor,
                            from_end = from_end,
                            rows_below = rows_below,
                            topline_text = topline_text,
                        }
                    end
                end
            end
        end
        return anchors, views
    end

    local function resolve_anchor_range(anchor)
        local fallback, ordinal_range, seen = nil, nil, 0
        for _, range in ipairs(state.regions) do
            if range.kind == anchor.range_kind then
                seen = seen + 1
                if anchor.target ~= nil and range.target == anchor.target then return range end
                fallback = fallback or range
                if anchor.ordinal and seen == anchor.ordinal then ordinal_range = range end
            end
        end
        if
            anchor.range_kind == "separator"
            or anchor.range_kind == "tool_summary"
            or anchor.range_kind == "cards"
            or anchor.range_kind == "attachment"
        then
            return ordinal_range or fallback
        end
    end

    local function resolve_anchor_row(buf, anchor)
        if anchor.kind == "draft" then
            local first, finish = draft_range(buf)
            if first < finish then return math.min(finish, first + 1 + anchor.offset) end
        elseif anchor.kind == "inline" then
            local first, finish = inline_range()
            if first and finish and finish > first then return math.min(finish, first + 1 + anchor.offset) end
        else
            local range = resolve_anchor_range(anchor)
            if range then return math.min(range.last, range.first + 1 + anchor.offset) end
        end
    end

    local function restore_cursor_anchors(buf, anchors)
        local count = vim.api.nvim_buf_line_count(buf)
        for win, anchor in pairs(anchors) do
            if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
                local row = resolve_anchor_row(buf, anchor)
                if row then
                    row = math.max(1, math.min(count, row))
                    local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
                    local col = math.max(0, math.min(anchor.col, #line))
                    local cur = vim.api.nvim_win_get_cursor(win)
                    if cur[1] ~= row or cur[2] ~= col then vim.api.nvim_win_set_cursor(win, { row, col }) end
                end
            end
        end
    end

    local function follows_output(anchor)
        if not anchor then return false end
        if anchor.kind == "draft" then return true end
        if anchor.kind == "inline" then return state.inline_edit ~= nil and state.inline_edit.queue_item ~= nil end
        return anchor.kind == "region" and anchor.range_kind == "queue"
    end

    local function restore_view_anchors(buf, views, pin_tail, cursor_anchors)
        if not views then return end
        local count = vim.api.nvim_buf_line_count(buf)
        local insert_mode = vim.api.nvim_get_mode().mode:match "^[iR]" ~= nil
        for win, view in pairs(views) do
            if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
                local follow = follows_output(cursor_anchors and cursor_anchors[win])
                local restore_tail = ((pin_tail and view.from_end) or follow) and not insert_mode
                local restored = false
                if restore_tail then
                    local rows_below = follow and 0 or (view.rows_below or 0)
                    local ok = pcall(vim.api.nvim_win_call, win, function()
                        local saved = vim.fn.winsaveview()
                        vim.cmd "keepjumps normal! Gzb"
                        if rows_below > 0 then vim.cmd(("keepjumps normal! %d\\<C-e>"):format(rows_below)) end
                        local target = vim.fn.winsaveview().topline
                        vim.fn.winrestview(saved)
                        local cur_row = vim.api.nvim_win_get_cursor(win)[1]
                        local height = vim.api.nvim_win_get_height(win)
                        target = math.max(cur_row - height + 1, math.min(cur_row, target))
                        vim.fn.winrestview { topline = target }
                    end)
                    restored = ok
                end
                local row
                if not restored and not follow then
                    if pin_tail and view.from_end then
                        row = count - view.from_end
                    elseif view.anchor then
                        row = resolve_anchor_row(buf, view.anchor)
                    end
                end
                local text = view.topline_text
                if row and view.anchor and view.anchor.kind == "region" and text and #text >= 8 then
                    local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1]
                    if line ~= text then
                        local range = resolve_anchor_range(view.anchor)
                        if range then
                            local best_row, best_len, second_len = nil, 0, 0
                            local lines = vim.api.nvim_buf_get_lines(buf, range.first, range.last, false)
                            for i, candidate in ipairs(lines) do
                                local len = 0
                                local limit = math.min(#candidate, #text)
                                while len < limit and candidate:sub(len + 1, len + 1) == text:sub(len + 1, len + 1) do
                                    len = len + 1
                                end
                                if len > best_len then
                                    best_row, second_len, best_len = range.first + i, best_len, len
                                elseif len > second_len then
                                    second_len = len
                                end
                            end
                            if best_row and best_len >= 8 and best_len > second_len then row = best_row end
                        end
                    end
                end
                if row then
                    row = math.max(1, math.min(count, row))
                    local topline = row
                    vim.api.nvim_win_call(win, function() vim.fn.winrestview { topline = topline } end)
                end
            end
        end
    end

    function M.render(saved_view, segment)
        if closed then return end
        if ui.pending_reject or (state.read_only and not state.buf) then
            ui.render_dirty = true
            return
        end
        local buf = ensure_buffer()
        if not buf then return end
        if saved_view then ui.render_pending = false end
        local completion = completion_snapshot(buf)
        local completion_win, completion_view, completion_pos, completion_tick
        if completion then
            completion_win = vim.api.nvim_get_current_win()
            local cur = vim.api.nvim_win_get_cursor(completion_win)
            completion_view = vim.fn.winsaveview()
            completion_pos = vim.fn.screenpos(completion_win, cur[1], cur[2] + 1)
            completion_tick = vim.api.nvim_buf_get_changedtick(buf)
        end
        state.rendering = true
        if state.inline_edit and state.inline_edit.first then
            if (state.inline_edit.nlines or 0) < 1 then
                state.inline_edit.lines = { "" }
                state.inline_edit.nlines = 1
            else
                local first, last = inline_range()
                if first and last and last > first then
                    state.inline_edit.lines = vim.api.nvim_buf_get_lines(buf, first, last, false)
                    state.inline_edit.nlines = #state.inline_edit.lines
                end
            end
        end
        local before_seq
        local function before_write()
            if before_seq then return end
            -- A render should not join the preceding user edit into its undo entry.
            vim.bo[buf].undolevels = vim.bo[buf].undolevels
            before_seq = undo_sequence(buf)
        end
        local start, finish = draft_range(buf)
        if start == finish then before_write() end
        ensure_draft(buf)
        local render_width = viewport_size()
        local width_changed = ui.last_render_width ~= nil and ui.last_render_width ~= render_width
        ui.last_render_width = render_width
        local cursor_anchors, view_anchors = capture_cursor_anchors(buf)
        local stream = ui.stream
        local edit = state.inline_edit
        local streaming = stream
            and stream.target == segment
            and not ui.render_dirty
            and start < finish
            and (not edit or (edit.range and edit.range.last == edit.first + edit.nlines))
            and not (type(segment) == "table" and images.has_markdown_image(segment.text))
        if streaming then
            ---@cast stream -nil
            local width = viewport_size()
            local lines = vim.split(render().agent_text(segment, width), "\n", { plain = true })
            patch_lines(buf, stream.first, stream.last, lines, before_write)
            highlight_comment_lines(buf, stream.first, stream.first + #lines)
            regions.resize(state, stream, stream.first + #lines)
            if edit then edit.first = edit.range.first end
        else
            local parts, pending_lines, pending_entries, queue_parts = render_lines()
            render_transcript(buf, parts, queue_parts, before_write)
            render_cards(buf, pending_lines, pending_entries, before_write)
        end
        if before_seq then
            vim.bo[buf].undolevels = vim.bo[buf].undolevels
            local seq = undo_sequence(buf)
            if seq ~= before_seq then ui.render_undo[seq] = before_seq end
        end
        sync_image_rows(buf)
        restore_cursor_anchors(buf, cursor_anchors)
        restore_view_anchors(buf, view_anchors, width_changed, cursor_anchors)
        sync_rule(buf)
        sync_winbar(buf)
        if saved_view and vim.api.nvim_get_current_buf() == buf then
            ui.focus_draft_after_render = nil
            vim.fn.winrestview(saved_view)
        end
        local p = ui.preview
        if not streaming and p and p.win and vim.api.nvim_win_is_valid(p.win) then
            local stale = false
            local anchor = p.anchor
            if p.block and anchor then
                local range = regions.at(state, anchor[1])
                if not range or range.target ~= p.block then stale = true end
            end
            if not stale and anchor then
                local cur_line = vim.api.nvim_buf_get_lines(buf, anchor[1] - 1, anchor[1], false)[1]
                if cur_line ~= p.anchor_line then stale = true end
                if not stale and p.anchor_screen_row and p.source_win and vim.api.nvim_win_is_valid(p.source_win) then
                    local sp = vim.fn.screenpos(p.source_win, anchor[1], anchor[2] + 1)
                    if not sp or sp.row ~= p.anchor_screen_row then stale = true end
                end
            end
            if stale then close_preview() end
        end
        sync_editability(buf)
        update_input_decorations()
        if ui.reveal_attachments_win and not streaming then
            local win = ui.reveal_attachments_win
            ui.reveal_attachments_win = nil
            if
                win == vim.api.nvim_get_current_win()
                and vim.api.nvim_get_current_buf() == buf
                and #state.pending_rows > 0
                and draft_has_cursor(buf)
            then
                buffer_view().reveal_attachments(buf)
            end
        end
        if has_inline_images() then
            refresh_inline_images()
            schedule_inline_refresh()
        end
        ui.render_dirty = false
        state.rendering = false
        if not state.shadow_lines then state.shadow_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false) end
        ui.last_undo_seq = undo_sequence(buf)
        if vim.api.nvim_get_current_buf() == buf and not vim.fn.mode(1):match "^[iR]" then
            ui.normal_cursor_row = vim.api.nvim_win_get_cursor(0)[1]
        end
        if ui.focus_draft_after_render then
            ui.focus_draft_after_render = nil
            local question_mgr = state._question_manager
            if
                not state.read_only
                and vim.api.nvim_get_current_buf() == buf
                and not (question_mgr and question_mgr.active)
            then
                focus_prompt(false)
            end
        end
        if
            completion
            and vim.api.nvim_get_current_win() == completion_win
            and vim.api.nvim_get_current_buf() == buf
        then
            local cur = vim.api.nvim_win_get_cursor(completion_win)
            local view = vim.fn.winsaveview()
            local pos = vim.fn.screenpos(completion_win, cur[1], cur[2] + 1)
            if
                completion_tick ~= vim.api.nvim_buf_get_changedtick(buf)
                or not vim.deep_equal(completion_view, view)
                or not vim.deep_equal(completion_pos, pos)
            then
                refresh_completion(completion)
            end
        end
    end

    function M.toggle_diffs(force)
        if force == nil then force = not state.show_diffs end
        local enabled = config.set_show_edit_diffs(force)
        if enabled ~= state.show_diffs then
            state.show_diffs = enabled
            M.render()
        end
        return enabled
    end

    function M.set_verbosity(value)
        if value == nil then return state.verbosity end
        local level = config.set_verbosity(value)
        if level and level ~= state.verbosity then
            state.verbosity = level
            M.render()
            for _, win in ipairs(vim.fn.win_findbuf(state.buf)) do
                regions.setup_window(win, true)
            end
        end
        return level
    end

    function M.schedule_render(segment)
        -- A structural change always takes precedence over coalesced text chunks.
        if ui.stream and ui.stream.target ~= segment then ui.stream = nil end
        if closed or ui.render_pending then return end
        local buf = state.buf
        if
            (state.read_only and not buf)
            or (buf and vim.api.nvim_buf_is_valid(buf) and #vim.fn.win_findbuf(buf) == 0)
        then
            ui.render_dirty = true
            return
        end
        ui.render_pending = true
        scheduler.defer(state, function()
            if not ui.render_pending then return end
            ui.render_pending = false
            if closed then return end
            local target = state.buf
            if target and vim.api.nvim_buf_is_valid(target) and #vim.fn.win_findbuf(target) == 0 then
                ui.render_dirty = true
                return
            end
            if not target or (vim.api.nvim_buf_is_valid(target) and vim.api.nvim_buf_is_loaded(target)) then
                M.render(nil, segment)
            end
        end)
    end

    register_view = function(id)
        local conn = state.connection
        if not conn or type(id) ~= "string" or id == "" then return end
        local view = {
            controller = M,
            state = state,
            handle_update = handle_update,
            handle_server_request = handle_server_request,
            on_connection_exit = function()
                elicitation().dismiss(state, "connection_exit")
                state.steer_inflight = nil
                steering.demote(state.prompt_queue)
                machine().dispatch(state, "exit")
                set_activity(nil)
                if state.read_only and not state.buf then
                    vim.schedule(M.close)
                    return
                end
                M.schedule_render()
            end,
        }
        conn.views[id] = view
        state.view = view
    end

    unregister_view = function(id)
        local conn = state.connection
        if not conn or not id or not conn.views then return end
        local view = conn.views[id]
        if view and view.controller == M then conn.views[id] = nil end
    end

    M.apply_subagent_update = function(update)
        if type(update) ~= "table" then return end
        local changed = false
        state.replayed = state.connection.owner_state.conn == "loading"
        if update.title ~= nil then
            local title = H.scalar_text(update.title)
            if title ~= state.session_title then changed = true end
            state.session_title = title
            if state.read_only then state.name = state.session_title end
        end
        if update.description ~= nil then
            local description = H.scalar_text(update.description)
            if description ~= state.subagent_description then changed = true end
            state.subagent_description = description
        end
        if update.capabilities ~= nil then
            state.subagent_capabilities = update.capabilities == vim.NIL and nil or update.capabilities
        end
        if type(update.cwd) == "string" and update.cwd ~= "" then
            if update.cwd ~= state.cwd then changed = true end
            set_cwd(update.cwd)
        end
        if update.state ~= nil then
            changed = true
            local snapshot = update.state
            if snapshot == vim.NIL then
                state.subagent_state = nil
                state.subagent_stop_reason = nil
                state.subagent_error = nil
                machine().dispatch(state, "subagent")
                if state.read_only and state.conn ~= "dead" then set_activity(nil) end
            elseif type(snapshot) == "table" then
                local name = tostring(snapshot.state or "")
                state.subagent_state = name
                state.subagent_stop_reason = H.scalar_text(snapshot.stopReason)
                state.subagent_error = type(snapshot.error) == "table" and H.scalar_text(snapshot.error.message) or nil
                machine().dispatch(state, "subagent")
                if name == "running" then
                    set_activity "working"
                else
                    set_activity(nil)
                end
            end
        end
        state.updated_at = os.time()
        if changed then state._on_change() end
        M.schedule_render()
    end

    local function child_status_snapshot(params)
        local status = tostring(params.status or "")
        if status == "completed" then
            return { state = "completed", stopReason = "end_turn" }
        elseif status == "failed" then
            local err = params.error
            local message
            if type(err) == "string" then
                message = err
            elseif type(err) == "table" then
                message = H.scalar_text(err.message)
                if not message and type(err.data) == "table" then message = H.scalar_text(err.data.message) end
                if not message then message = H.scalar_text(err.name) end
            end
            return { state = "failed", stopReason = "error", error = message and { message = message } or err }
        elseif status == "interrupted" then
            return { state = "cancelled" }
        elseif status == "running" or status == "created" then
            return { state = "running" }
        elseif status ~= "" then
            return { state = status }
        end
    end

    M._child_session_update = function(params)
        if type(params) ~= "table" then return end
        local child_id = params.childSessionId
        if type(child_id) ~= "string" or child_id == "" or child_id == state.session_id then return end
        if params.parentSessionId and params.parentSessionId ~= state.session_id then return end
        local title = H.scalar_text(params.title)
        if params.type == "status" then
            local snapshot = child_status_snapshot(params)
            local info = { sessionId = child_id, title = title }
            if snapshot then info.state = snapshot end
            local child, created = ensure_child_session(info)
            if child and not created then child.apply_subagent_update { title = title, state = snapshot } end
        elseif params.type == "update" then
            local update = type(params.update) == "table" and params.update or nil
            if not update then return end
            local child = state.children[child_id]
            if not child then
                child = ensure_child_session {
                    sessionId = child_id,
                    title = title,
                    state = { state = "running" },
                }
            elseif title then
                child.apply_subagent_update { title = title }
            end
            if child then
                local view = state.connection and state.connection.views and state.connection.views[child_id]
                if view and view.handle_update then view.handle_update { sessionId = child_id, update = update } end
            end
        else
            return
        end
        state.updated_at = os.time()
        M.schedule_render()
    end

    function M._attach_child(ctx, info)
        if not ctx or not ctx.connection or type(info) ~= "table" then return false end
        if type(info.sessionId) ~= "string" or info.sessionId == "" then return false end
        state.connection = ctx.connection
        state.read_only = true
        state.parent_session_id = ctx.parent_session_id
        state.parent_controller = ctx.parent_controller
        state.parent_token = ctx.parent_token
        state.depth = ctx.depth or 1
        state.cmd = ctx.cmd
        state.harness = ctx.harness
        machine().dispatch(state, "child_attach")
        state.session_id = info.sessionId
        state.session_title = type(info.title) == "string" and info.title or nil
        state.name = state.session_title
        state.subagent_description = type(info.description) == "string" and info.description or nil
        state.subagent_capabilities = type(info.capabilities) == "table" and info.capabilities or nil
        session_state.reset_transcript(state)
        state.updated_at = os.time()
        state.started_at = os.time()
        if type(info.cwd) == "string" and info.cwd ~= "" then
            set_cwd(info.cwd)
        else
            set_cwd(ctx.cwd)
        end
        state.child_uri = desired_buf_name()
        register_view(info.sessionId)
        M.apply_subagent_update(info)
        ui.render_dirty = true
        return true
    end

    function M._read_child(buf)
        state.buf = buf
        ensure_buffer()
        M.render()
    end

    function M.open_split(opts)
        if closed then return nil end
        opts = opts or {}
        local buf = ensure_buffer()
        if not buf then return nil end
        local wins = vim.fn.win_findbuf(buf)
        for _, win in ipairs(wins) do
            if vim.api.nvim_win_is_valid(win) then
                state.host_win = win
                if opts.focus then vim.api.nvim_set_current_win(win) end
                return win
            end
        end
        if #vim.api.nvim_list_uis() == 0 then return nil end
        local anchor = opts.win and vim.api.nvim_win_is_valid(opts.win) and opts.win or fallback_main_window()
        local tab = anchor and vim.api.nvim_win_get_tabpage(anchor) or 0
        local target = opts.win or rightmost_normal_window(tab)
        if not target or target == 0 then target = anchor or vim.api.nvim_get_current_win() end
        local enter = opts.focus == true
        local ok, win = pcall(vim.api.nvim_open_win, buf, enter, {
            split = opts.direction or "right",
            win = target,
        })
        if not ok or not win then return nil end
        buffer_view().setup_window(win)
        state.host_win = win
        M.render()
        if enter and not state.read_only then focus_prompt(false) end
        return win
    end

    close_preview = function()
        local p = ui.preview
        if not p then return end
        ui.preview = nil
        if p.img_id then pcall(vim.ui.img.del, p.img_id) end
        local cur = vim.api.nvim_get_current_win()
        if p.win and vim.api.nvim_win_is_valid(p.win) then pcall(vim.api.nvim_win_close, p.win, true) end
        if p.buf and vim.api.nvim_buf_is_valid(p.buf) then pcall(vim.api.nvim_buf_delete, p.buf, { force = true }) end
        if cur == p.win and p.source_win and vim.api.nvim_win_is_valid(p.source_win) then
            pcall(vim.api.nvim_set_current_win, p.source_win)
        end
        if has_inline_images() then schedule_inline_refresh() end
    end

    local function register_preview(win, buf, src_win, meta)
        local anchor, anchor_line, anchor_screen_row
        if src_win and vim.api.nvim_win_is_valid(src_win) then
            local ok, cur = pcall(vim.api.nvim_win_get_cursor, src_win)
            if ok then
                anchor = { cur[1], cur[2] }
                local src_buf = vim.api.nvim_win_get_buf(src_win)
                anchor_line = vim.api.nvim_buf_get_lines(src_buf, cur[1] - 1, cur[1], false)[1]
                local sp = vim.fn.screenpos(src_win, cur[1], cur[2] + 1)
                anchor_screen_row = sp and sp.row or nil
            end
        end
        ui.preview = {
            win = win,
            buf = buf,
            source_win = src_win,
            anchor = anchor,
            anchor_line = anchor_line,
            anchor_screen_row = anchor_screen_row,
            block = meta and meta.block or nil,
        }
        local popts = { buffer = buf, nowait = true, silent = true }
        vim.keymap.set("n", "q", function() close_preview() end, popts)
        vim.keymap.set("n", "<C-c>", function() close_preview() end, popts)
        vim.keymap.set("n", "K", function() close_preview() end, popts)
    end

    local function open_preview(lines, opts)
        opts = opts or {}
        if #lines == 0 then lines = { "" } end
        local src_win = vim.api.nvim_get_current_win()
        local buf, win = vim.lsp.util.open_floating_preview(lines, opts.filetype, {
            wrap = opts.wrap == true,
            title = opts.title,
            width = opts.width,
            height = opts.height,
            close_events = {},
        })
        if not buf or not win then return false end
        vim.api.nvim_set_option_value("winhighlight", "Normal:NormalFloat", { scope = "local", win = win })
        register_preview(win, buf, src_win, { block = opts.block })
        if has_inline_images() then
            refresh_inline_images()
            schedule_inline_refresh_after_redraw()
        end
        return true
    end

    local function tool_hover_lines(block, body_lines)
        local header = tool_summary(block, nil, true)
        if block.scope then
            header = H.short_session_id(tostring(block.scope):gsub("^session:", "")) .. " · " .. header
        end
        local lines = vim.split(header, "\n", { plain = true })
        lines[#lines + 1] = ""
        vim.list_extend(lines, body_lines)
        return lines
    end

    local function preview_diff(block)
        local patch = tool_patch(block)
        if not patch then return false end
        return open_preview(tool_hover_lines(block, vim.split(patch, "\n", { plain = true })), {
            title = " " .. tool_label(block) .. " ",
            filetype = "diff",
            wrap = false,
            block = block,
        })
    end

    local function tool_result_lines(block)
        local lines = {}
        local function add_block(text)
            if type(text) ~= "string" or text == "" then return end
            for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
                lines[#lines + 1] = line
            end
        end
        local function add_labeled(label, text)
            if type(text) ~= "string" or text == "" then return end
            if #lines > 0 then lines[#lines + 1] = "" end
            lines[#lines + 1] = label .. ":"
            add_block(text)
        end
        local parts = {}
        for _, item in ipairs(type(block.content) == "table" and block.content or {}) do
            if type(item) == "table" then
                if item.type == "text" then
                    parts[#parts + 1] = tostring(item.text or "")
                elseif item.type == "content" then
                    local inner = item.content
                    if type(inner) == "table" then
                        if inner.type == "text" then
                            parts[#parts + 1] = tostring(inner.text or "")
                        elseif inner.type == "resource" and type(inner.resource) == "table" then
                            parts[#parts + 1] = tostring(inner.resource.text or inner.resource.uri or "")
                        else
                            parts[#parts + 1] = H.chunk_text(inner)
                        end
                    elseif type(inner) == "string" then
                        parts[#parts + 1] = inner
                    end
                elseif item.type == "resource" and type(item.resource) == "table" then
                    parts[#parts + 1] = tostring(item.resource.text or item.resource.uri or "")
                elseif item.type == "resource_link" then
                    parts[#parts + 1] = tostring(item.name or item.uri or "[resource]")
                elseif item.type == "terminal" then
                    local output = state.transcript.terminals[item.terminalId]
                    parts[#parts + 1] = output and table.concat(output):gsub("\r\n", "\n")
                        or "[terminal " .. tostring(item.terminalId or "") .. "]"
                elseif item.type == "image" then
                    parts[#parts + 1] = "[image]"
                end
            elseif type(item) == "string" then
                parts[#parts + 1] = item
            end
        end
        local content_text = table.concat(parts, "")
        add_block(content_text)
        local output = block.rawOutput
        if type(output) == "string" then
            add_labeled("Output", output)
        elseif type(output) == "table" then
            local handled = {}
            local function take(key, label)
                local value = output[key]
                if value == nil or value == vim.NIL then return end
                handled[key] = true
                local text = H.scalar_text(value)
                if not text then text = H.json_text(value) end
                add_labeled(label or key, text)
            end
            take("stdout", "stdout")
            take("stderr", "stderr")
            take("output", "output")
            take("result", "result")
            take("content", "content")
            take("text", "text")
            take("error", "error")
            take("diff", "diff")
            take("patch", "patch")
            local rest = {}
            for key, value in pairs(output) do
                if not handled[key] and key ~= "metadata" and value ~= vim.NIL then rest[key] = value end
            end
            if next(rest) then add_labeled("output", H.json_text(rest)) end
        end
        if #lines == 0 then
            local detail = tool_detail(block, H.shell_tool_name(block), true) or block.title or block.name
            local status = tostring(H.tool_status_label(block))
            lines[#lines + 1] = "No output yet (" .. status .. ")"
            if detail and detail ~= "" then
                for _, line in ipairs(vim.split(tostring(detail), "\n", { plain = true })) do
                    lines[#lines + 1] = line
                end
            end
        end
        return lines
    end

    local function preview_tool_result(block)
        local lines = tool_result_lines(block)
        if #lines == 0 then return false end
        return open_preview(tool_hover_lines(block, lines), {
            title = " " .. tool_label(block) .. " ",
            filetype = "text",
            wrap = true,
            block = block,
        })
    end

    local function show_image_preview_png(png, title)
        local w, h = images.png_dimensions(png)
        if not w or not h then
            add_system "image preview: invalid PNG"
            return false
        end
        local src_win = vim.api.nvim_get_current_win()
        local win_border = vim.o.winborder ~= "" and vim.o.winborder or nil
        local opts = {
            relative = "editor",
            row = 0,
            col = 0,
            width = vim.o.columns,
            height = vim.o.lines,
            style = "minimal",
            zindex = (vim.api.nvim_win_get_config(0).zindex or 49) + 1,
        }
        if win_border then
            opts.border = win_border
            opts.title = title or " image "
            opts.title_pos = "center"
        end
        local buf = vim.api.nvim_create_buf(false, true)
        local opened, win = pcall(vim.api.nvim_open_win, buf, false, opts)
        if not opened or not win then
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
            add_system "image preview could not open"
            return false
        end
        vim.api.nvim_set_option_value("winhighlight", "Normal:NormalFloat", { scope = "local", win = win })
        vim.wo[win].foldenable = false
        vim.wo[win].wrap = false
        vim.wo[win].winfixbuf = true
        local iw = math.max(1, vim.api.nvim_win_get_width(win))
        local ih = math.max(1, vim.api.nvim_win_get_height(win))
        local display_rows = {}
        for i = 1, ih do
            display_rows[i] = ""
        end
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, display_rows)
        vim.bo[buf].modifiable = false
        vim.bo[buf].bufhidden = "wipe"
        vim.cmd "redraw"
        local img_w, img_h = fit_image_cells(w, h, iw, ih)
        local row_off = math.floor((ih - img_h) / 2)
        local col_off = math.floor((iw - img_w) / 2)
        local sp = vim.fn.screenpos(win, 1, 1)
        local img_row, img_col
        if sp and sp.row and sp.row > 0 and sp.col and sp.col > 0 then
            img_row, img_col = sp.row, sp.col
        else
            local wpos = vim.api.nvim_win_get_position(win)
            local cfg = vim.api.nvim_win_get_config(win)
            local border = type(cfg.border) == "table" and #cfg.border > 0 and 1 or 0
            img_row, img_col = wpos[1] + 1 + border, wpos[2] + 1 + border
        end
        img_row = img_row + row_off
        img_col = img_col + col_off
        local win_zindex = vim.api.nvim_win_get_config(win).zindex or 50
        local ok, img_id = pcall(vim.ui.img.set, png, {
            row = img_row,
            col = img_col,
            width = img_w,
            height = img_h,
            zindex = win_zindex + 1,
        })
        if not ok then
            pcall(vim.api.nvim_win_close, win, true)
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
            add_system("image preview failed: " .. tostring(img_id))
            return false
        end
        register_preview(win, buf, src_win)
        ui.preview.img_id = img_id
        if has_inline_images() then
            refresh_inline_images()
            schedule_inline_refresh_after_redraw()
        end
        return true
    end

    local function open_image_preview(att)
        if ui.img_supported == nil then
            local ok, supported = pcall(vim.ui.img._supported, { timeout = 500 })
            ui.img_supported = ok and supported or false
        end
        if not ui.img_supported then
            add_system "terminal does not support image preview"
            return false
        end
        local title = att.path and (" " .. vim.fs.basename(att.path) .. " ") or " image "
        local png = image_png_raw(att)
        if png then return show_image_preview_png(png, title) end
        local origin_win = vim.api.nvim_get_current_win()
        local origin_pos = vim.api.nvim_win_get_cursor(origin_win)
        ensure_png_async(att, function(converted)
            if closed or ui.preview then return end
            if not vim.api.nvim_win_is_valid(origin_win) or vim.api.nvim_get_current_win() ~= origin_win then return end
            if vim.api.nvim_get_current_buf() ~= state.buf then return end
            local cur = vim.api.nvim_win_get_cursor(origin_win)
            if cur[1] ~= origin_pos[1] or cur[2] ~= origin_pos[2] then return end
            if not converted then
                add_system("image preview could not convert (" .. tostring(att.mime) .. ")")
                return
            end
            show_image_preview_png(converted, title)
        end)
        return true
    end

    function M.preview_under_cursor()
        local preview = ui.preview
        if preview then
            if preview.win and vim.api.nvim_win_is_valid(preview.win) then
                vim.api.nvim_set_current_win(preview.win)
                return true
            end
            close_preview()
            return true
        end
        if not state.buf or vim.api.nvim_get_current_buf() ~= state.buf then return false end
        local block = preview_at_cursor()
        if block and block.kind == "tool" then
            if preview_diff(block) then return true end
            if preview_tool_result(block) then return true end
        elseif block then
            local title, lines = render().message_preview(block, H.system_notification)
            return open_preview(lines, { title = " " .. title .. " ", filetype = "text", wrap = true, block = block })
        end
        sync_image_rows(state.buf)
        local row = pending_card_under_cursor() or card_row_under_cursor(ui.image_cards)
        if row then return open_image_preview(row.att) end
        local cur = vim.api.nvim_win_get_cursor(0)
        local line = vim.api.nvim_buf_get_lines(state.buf, cur[1] - 1, cur[1], false)[1]
        local path = images.path_at_cursor(line, cur[2], state.cwd)
        if not path then return false end
        local att = file_images.get(path, state.cwd, drop_pending_image, "__preview__")
        if not att then return false end
        return open_image_preview(att)
    end

    local function settle_steer_callback(item, outcome)
        if type(item) ~= "table" or type(item.on_steer_settled) ~= "function" then return end
        local cb = item.on_steer_settled
        item.on_steer_settled = nil
        vim.schedule(function() pcall(cb, outcome) end)
    end

    local function demote_steering()
        for _, qitem in ipairs(state.prompt_queue or {}) do
            if steering.is_pending(qitem) then settle_steer_callback(qitem, "queued") end
        end
        steering.demote(state.prompt_queue)
    end

    M._pump_steering = function()
        if state.steer_inflight or state.rewind_pending then return end
        local front = state.prompt_queue[1]
        if not front or not steering.is_pending(front) then
            demote_steering()
            return
        end
        if state.turn ~= "running" or not state.steering_supported or elicitation().summary(state).pending > 0 then
            demote_steering()
            return
        end
        if not transport_job() or not state.session_id then
            demote_steering()
            return
        end
        if front.steer_state ~= "pending" then return end
        front.steer_state = "inflight"
        state.steer_inflight = front
        local session_id = state.session_id
        local reply = state.transcript.turn_reply
        local revision = reply and reply.revision
        request(steering.METHOD, {
            sessionId = session_id,
            prompt = steering.prompt_content { front },
            -- Keep ownership of the fallback prompt if the turn ends during delivery.
            _meta = { steering = { idleBehavior = "promptRequired" } },
        }, function(err, result)
            if state.session_id ~= session_id or state.steer_inflight ~= front then
                settle_steer_callback(front, "queued")
                return
            end
            state.steer_inflight = nil
            local outcome = type(result) == "table" and result.outcome or nil
            if not err and (outcome == "injected" or outcome == "startedNewTurn") then
                local index = queue_index(front)
                if index then table.remove(state.prompt_queue, index) end
                front.steer_state = nil
                front.delivered = true
                front.reply, front.reply_revision = reply, revision
                if state.connection.protocol_version == 1 then
                    close_tail_agent()
                    table.insert(state.transcript.blocks, {
                        kind = "user",
                        text = front.text or "",
                        attachments = front.attachments,
                        local_prompt = true,
                    })
                end
                state.updated_at = os.time()
                record_history()
                settle_steer_callback(front, "steered")
                -- The prompt may have finished before the steering acknowledgement.
                state._on_change()
            else
                demote_steering()
                state._on_change()
            end
            M.schedule_render()
            if state.prompt_in_flight then
                M._pump_steering()
            else
                demote_steering()
                flush_prompts()
            end
        end)
        M.schedule_render()
    end

    local function execute_queued_rewind()
        local edit = state.inline_edit
        if not edit or not edit.block or not edit.queued_rewind or state.rewind_pending then return false end
        if state.prompt_in_flight or state.status ~= "ready" or #state.prompt_queue > 0 then return false end
        submit_inline_edit()
        return state.rewind_pending ~= nil
    end

    flush_prompts = function()
        if state.status ~= "ready" or state.prompt_in_flight or state.steer_inflight then return end
        if elicitation().summary(state).pending > 0 then return end
        if execute_queued_rewind() then return end
        if #state.prompt_queue == 0 then return end
        local take = #state.prompt_queue
        -- Don't send a queued prompt between entering Insert mode and the first change.
        local editing_queue = state.inline_edit and state.inline_edit.queue_item or ui.insert_queue
        if editing_queue then
            for i, queued_item in ipairs(state.prompt_queue) do
                if queued_item == editing_queue then
                    take = i - 1
                    break
                end
            end
        end
        if take == 0 then
            steering.demote(state.prompt_queue, "queued")
            return
        end
        local items = {}
        for _ = 1, take do
            items[#items + 1] = table.remove(state.prompt_queue, 1)
        end
        steering.demote(items, "sent")
        steering.demote(state.prompt_queue, "queued")
        local reply = { revision = 0 }
        state.transcript.turn_reply = reply
        state.turn_seq = state.turn_seq + 1
        machine().dispatch(state, "prompt_start")
        state.transcript.tools = {}
        set_activity "thinking"
        emit_turn_config_separators()
        local prompt_blocks = {}
        for i, item in ipairs(items) do
            if type(item) == "table" then
                item.delivered, item.reply, item.reply_revision = true, reply, 0
            end
            local text = type(item) == "table" and item.text or item
            local attachments = type(item) == "table" and item.attachments or nil
            local block = { kind = "user", text = text or "", attachments = attachments, local_prompt = true }
            if i == 1 then state.transcript.turn_prompt = block end
            table.insert(state.transcript.blocks, block)
            prompt_blocks[i] = block
        end
        local thread = state.conversation
        local pending_handoff = thread and thread.pendingHandoff
        if pending_handoff then thread.pendingHandoff = nil end
        local prompt = steering.prompt_content(items)
        local prompt_texts = {}
        for _, item in ipairs(items) do
            local text = type(item) == "table" and item.text or item
            if type(text) == "string" and text ~= "" then prompt_texts[#prompt_texts + 1] = text end
        end
        local cur_uri = state.buf and vim.api.nvim_buf_is_valid(state.buf) and vim.api.nvim_buf_get_name(state.buf)
            or nil
        if type(cur_uri) ~= "string" or not cur_uri:match "^acp://%S+$" then
            cur_uri = agents.buffer_name(M.agent_info())
        end
        local ignore_uris = pending_handoff and pending_handoff.source_uri and { [pending_handoff.source_uri] = true }
            or nil
        local ref_note = registry().thread_reference_note(table.concat(prompt_texts, "\n"), {
            current_uri = cur_uri,
            ignore_uris = ignore_uris,
        })
        if ref_note then table.insert(prompt, 1, { type = "text", text = ref_note }) end
        if pending_handoff then
            table.insert(prompt, 1, { type = "text", text = handoff.context_text(pending_handoff) })
        end
        local parts = {}
        for _, part in ipairs(prompt) do
            if type(part) == "table" and part.type == "text" and type(part.text) == "string" then
                parts[#parts + 1] = part.text
            end
        end
        local group = { parts = parts }
        for _, block in ipairs(prompt_blocks) do
            block.prompt_group = group
        end
        M.schedule_render()
        request("session/prompt", {
            sessionId = state.session_id,
            prompt = prompt,
        }, function(err, result)
            reply.done = true
            if err then
                reply.error = "Agent prompt failed: " .. H.json_text(err)
            elseif state.turn == "cancelling" then
                reply.error = "Agent turn was cancelled."
            elseif result and result.stopReason and result.stopReason ~= "end_turn" then
                reply.error = "Agent turn stopped: " .. tostring(result.stopReason)
            end
            state.transcript.turn_reply = nil
            state.transcript.turn_prompt = nil
            machine().dispatch(state, "prompt_done")
            local tail = last_block()
            if tail and tail.kind == "agent" then tail.closed = true end
            set_activity(nil)
            if err then
                if thread and pending_handoff and state.conversation == thread and not thread.pendingHandoff then
                    thread.pendingHandoff = pending_handoff
                end
                add_system("prompt error: " .. H.json_text(err))
            elseif result and result.stopReason and result.stopReason ~= "end_turn" then
                local reason = tostring(result.stopReason):lower()
                local label
                if reason == "cancelled" or reason == "canceled" then
                    label = "Turn cancelled"
                elseif reason == "refusal" then
                    label = "Turn refused"
                else
                    label = "Turn stopped: " .. reason:gsub("_", " ")
                end
                add_indicator(label)
            end
            -- The bridge call can arrive before ACP reports the launch command or its output.
            local transcript = state.transcript
            local links = transcript.pending_worker_links
            if links then
                transcript.pending_worker_links = nil
                transcript.blocks = agents.restore_worker_links(transcript.blocks, links, H.system_notification, true)
            end
            record_history(links and agents.worker_links(transcript.blocks))
            local stop_reason = type(result) == "table"
                    and type(result.stopReason) == "string"
                    and result.stopReason:lower()
                or nil
            if err or (stop_reason ~= "cancelled" and stop_reason ~= "canceled") then
                pcall(require("acp.inbox").wake, {
                    id = state.token,
                    session_id = state.session_id,
                    harness = state.harness,
                })
            end
            M.schedule_render()
            flush_prompts()
        end)
    end

    local function apply_start_config(opts, done)
        local session_id = state.session_id
        local function fail_config(message, continue)
            if opts.strict_config and type(opts.on_error) == "function" then
                opts.on_error(message)
                return
            end
            add_system(message)
            if continue then continue() end
        end
        local function set_option(label, opt, wanted, next_step)
            if type(wanted) ~= "string" or wanted == "" then return next_step() end
            if not opt then
                return fail_config(
                    label == "model" and "agent does not advertise a model option"
                        or "agent does not advertise an effort option",
                    next_step
                )
            end
            local item = H.resolve_option_choice(opt, wanted)
            if not item then return fail_config(label .. " not available: " .. wanted, next_step) end
            local params = {
                sessionId = session_id,
                configId = H.option_id(opt),
                value = item.value,
            }
            if type(item.value) == "boolean" then params.type = "boolean" end
            request("session/set_config_option", params, function(err, result)
                if state.session_id ~= session_id then return end
                if err then return fail_config(("set %s error: %s"):format(label, H.json_text(err)), next_step) end
                if type(result) == "table" and type(result.configOptions) == "table" then
                    state.config_options = result.configOptions
                end
                next_step()
            end)
        end
        local function effort_step() set_option("effort", reasoning_option(), opts.effort, done) end
        local function model_step() set_option("model", model_option(), opts.model, effort_step) end
        model_step()
    end

    local function rewind_hook() return config.harness_rewind(state.harness, state.cmd) end

    local function can_rewind(target)
        if state.switching then
            vim.notify("ACP: wait for the harness switch before rewinding", vim.log.levels.WARN)
        elseif state.handoff then
            vim.notify("ACP: wait for the handoff to finish before rewinding", vim.log.levels.WARN)
        elseif not target then
            vim.notify("ACP: place the cursor on a sent message", vim.log.levels.WARN)
        elseif state.read_only then
            vim.notify("ACP: subagent sessions are read-only", vim.log.levels.WARN)
        elseif not target.rewind_cursor and not rewind_hook() then
            vim.notify("ACP: the agent provided no rewind point for this message", vim.log.levels.WARN)
        elseif state.rewind_pending then
            vim.notify("ACP: a rewind is already in progress", vim.log.levels.WARN)
        else
            return true
        end
        return false
    end

    function M.edit_turn(target)
        if not can_rewind(target) then return false end
        if not transport_job() or not state.session_id then
            vim.notify("ACP: no active session", vim.log.levels.WARN)
            return false
        end
        if state.inline_edit then
            if state.inline_edit.block == target then
                local first, last = inline_range()
                if first and last then
                    local row = vim.api.nvim_win_get_cursor(0)[1]
                    if row < first + 1 or row > last then
                        local target_row = math.max(first + 1, math.min(last, row))
                        vim.api.nvim_win_set_cursor(0, { target_row, 0 })
                    end
                    sync_editability(state.buf)
                end
                return true
            end
            vim.notify("ACP: finish the current edit first", vim.log.levels.WARN)
            return false
        end
        local lines = vim.split(target.text or "", "\n", { plain = true })
        if #lines == 0 then lines = { "" } end
        local attachments = clone_attachments(target.attachments)
        state.inline_edit = {
            block = target,
            lines = lines,
            nlines = #lines,
            attachments = attachments,
            original = target.text or "",
            undo_floor = undo_sequence(state.buf),
        }
        machine().dispatch(state, "edit_start")
        M.render()
        ui.undo_floor = undo_sequence(state.buf)
        ui.render_undo = {}
        state.inline_edit.undo_floor = ui.undo_floor
        local first, last = inline_range()
        if first and last then
            local row = vim.api.nvim_win_get_cursor(0)[1]
            if row < first + 1 or row > last then
                local target_row = math.max(first + 1, math.min(last, row))
                vim.api.nvim_win_set_cursor(0, { target_row, 0 })
            end
        end
        sync_editability(state.buf)
        return true
    end

    function M.rewind_from(target, on_success)
        if not can_rewind(target) then return end
        if state.status ~= "ready" or state.prompt_in_flight or #state.prompt_queue > 0 then
            vim.notify("ACP: wait for the current turn and queue to finish before rewinding", vim.log.levels.WARN)
            return
        end
        if not transport_job() or not state.session_id then return end
        if H.system_notification(target) or not vim.list_contains(state.transcript.blocks, target) then return end
        local cursor_id = target.rewind_cursor
        local hook = not cursor_id and rewind_hook() or nil
        local prompts, groups, ordinal
        if not cursor_id then
            prompts, groups, ordinal = {}, {}, nil
            local by_marker = {}
            for _, block in ipairs(state.transcript.blocks) do
                if block.kind == "user" and not H.system_notification(block) then
                    local index = #prompts + 1
                    prompts[index] = block.text
                    if block == target then ordinal = index end
                    local marker = block.prompt_group
                    local group = marker and by_marker[marker] or nil
                    if not group then
                        group = { prompts = {}, parts = marker and marker.parts or { block.text or "" } }
                        if marker then by_marker[marker] = group end
                        groups[#groups + 1] = group
                    end
                    group.prompts[#group.prompts + 1] = index
                end
            end
            if not ordinal then return end
        end
        local token = { cursor_id = cursor_id, target = target }
        state.rewind_pending = token
        machine().dispatch(state, "rewind_start")
        if vim.api.nvim_get_mode().mode:match "^[iR]" then vim.cmd "stopinsert" end
        sync_editability(state.buf)
        set_activity "rewinding"
        local timer
        local function finish(err)
            if state.rewind_pending ~= token then return end
            if not timer:is_closing() then timer:close() end
            state.rewind_pending = nil
            machine().dispatch(state, "rewind_done")
            set_activity(nil)
            sync_editability(state.buf)
            if err then vim.notify("ACP: " .. err, vim.log.levels.WARN) end
        end
        local function apply_result()
            if not rewind.truncate(state.transcript, target) then
                return finish "history changed. Reload the session"
            end
            local tail = last_block()
            if tail and tail.harness_switch then
                table.remove(state.transcript.blocks)
                state.conversation.label = nil
                state.turn_seq = 0
            end
            record_history(agents.worker_links(state.transcript.blocks))
            state.inline_edit = nil
            finish()
            local undolevels = vim.bo[state.buf].undolevels
            vim.bo[state.buf].undolevels = -1
            if on_success then on_success() end
            M.render()
            vim.bo[state.buf].undolevels = undolevels
            ui.undo_floor = undo_sequence(state.buf)
            ui.render_undo = {}
        end
        timer = vim.defer_fn(function() finish "rewind timed out" end, 90000)
        if cursor_id then
            request("session/rewind", { sessionId = state.session_id, cursorId = cursor_id }, function(err, result)
                if state.rewind_pending ~= token or not state.buf or not vim.api.nvim_buf_is_valid(state.buf) then
                    return
                end
                if err then return finish(type(err) == "table" and err.message or H.json_text(err)) end
                if not result then return finish "rewind failed" end
                if token.rewound_to and token.rewound_to ~= cursor_id then
                    return finish "the agent rewound to a different cursor. Reload the session"
                end
                apply_result()
            end)
        elseif hook then
            local function on_done(err)
                if state.rewind_pending ~= token or not state.buf or not vim.api.nvim_buf_is_valid(state.buf) then
                    return
                end
                if err and err ~= "" then return finish(tostring(err)) end
                apply_result()
            end
            local ctx = {
                cmd = state.cmd,
                cwd = state.cwd,
                harness = state.harness,
                session_id = state.session_id,
                prompts = prompts,
                groups = groups,
                ordinal = ordinal,
            }
            ctx.match_history = function(messages, join) return rewind.match_history(ctx, messages, join) end
            local ok, err = pcall(hook, ctx, on_done)
            if not ok then on_done(tostring(err)) end
        end
    end

    function M.show(focus)
        if show_buffer() then
            M.render()
            if focus then focus_prompt() end
            return true
        end
        return false
    end

    function M.is_empty()
        return not state.conversation
            and #state.transcript.blocks == 0
            and not state.handoff
            and not state.prompt_in_flight
            and #state.prompt_queue == 0
            and not state.loading
            and not state.rewind_pending
    end

    ---@param on_done? Coterie.ListCallback
    function M.list_sessions(on_done)
        if not transport_job() then
            if on_done then on_done(nil, "no active agent") end
            return false
        end
        local sc = state.agent_capabilities and state.agent_capabilities.sessionCapabilities
        if type(sc) ~= "table" or type(sc.list) ~= "table" then
            if on_done then on_done(nil, "agent does not support listing sessions") end
            return false
        end
        request("session/list", { cwd = state.cwd }, function(err, result)
            if err then
                if on_done then on_done(nil, "session/list error: " .. H.json_text(err)) end
                return
            end
            local raw = type(result) == "table" and type(result.sessions) == "table" and result.sessions or {}
            local spec = config.find_harness(state.harness, state.cmd)
            local filter = spec and spec.session_list_filter
            local items = {}
            for _, item in ipairs(raw) do
                if type(item) == "table" and type(item.sessionId) == "string" and (not filter or filter(item)) then
                    items[#items + 1] = item
                end
            end
            local entries = {}
            for _, item in ipairs(items) do
                entries[#entries + 1] = {
                    sessionId = item.sessionId,
                    title = item.title,
                    cwd = item.cwd or state.cwd,
                    harness = harness_name(),
                    cmd = state.cmd,
                    updatedAt = item.updatedAt,
                }
            end
            history.record_many(entries)
            if on_sessions then on_sessions(entries) end
            if on_done then on_done(items) end
        end)
        return true
    end

    ---@param target string|Coterie.HistoryEntry
    ---@param opts? Coterie.AttachOptions
    function M.attach_session(target, opts)
        opts = opts or {}
        if state.read_only then return false end
        if not transport_job() then
            vim.notify("ACP: no active agent", vim.log.levels.WARN)
            return false
        end
        if
            state.switching
            or state.handoff
            or state.prompt_in_flight
            or #state.prompt_queue > 0
            or state.rewind_pending
            or state.loading
        then
            vim.notify("ACP: wait for the current turn to finish before resuming", vim.log.levels.WARN)
            return false
        end
        local id = type(target) == "table" and target.sessionId or target
        if type(id) ~= "string" or id == "" then return false end
        local caps = state.agent_capabilities or {}
        local sc = type(caps.sessionCapabilities) == "table" and caps.sessionCapabilities or {}
        local method = caps.loadSession and "session/load" or (type(sc.resume) == "table" and "session/resume" or nil)
        if not method then
            if not state.session_id then
                machine().dispatch(state, "fail")
                add_system "agent does not support resuming sessions"
            end
            vim.notify("ACP: agent does not support resuming sessions", vim.log.levels.WARN)
            return false
        end

        elicitation().dismiss(state, "attach", { action = "decline" })
        clear_all_images()
        local thread = type(target) == "table" and target.conversation or nil
        local worker_links
        if type(target) == "table" then worker_links = history.worker_links(target) end
        local saved_blocks
        if thread ~= state.conversation then
            state.conversation = thread
            state.archived = conversation.restore(thread and thread.segments)
        elseif thread and thread.activeSnapshot and not state.session_id then
            saved_blocks = state.transcript.blocks
        end
        session_state.reset_transcript(state)
        reset_editor()
        state.parent_address = type(target) == "table" and target.parentAddress or nil
        state.parent_token = nil
        transcript_snapshot_name = type(target) == "table" and type(target.transcript) == "string" and target.transcript
            or nil
        state.session_id = id
        state.session_title = type(target) == "table" and type(target.title) == "string" and target.title or nil
        if type(target) == "table" and type(target.cwd) == "string" and target.cwd ~= "" then set_cwd(target.cwd) end
        if register_view then register_view(id) end
        machine().dispatch(state, "attach_start")
        set_activity "loading"
        M.schedule_render()

        local function active_writer_error(err)
            if type(err) ~= "table" then return false end
            local data = type(err.data) == "table" and err.data or nil
            if data and data.reason == "thread_active_writer" then return true end
            local details = data and data.details or ""
            return type(details) == "string" and details:find("active writer", 1, true) ~= nil
        end

        local function restore_turns()
            local first_message
            for i, block in ipairs(state.transcript.blocks) do
                if (block.kind == "user" and not H.system_notification(block)) or block.kind == "agent" then
                    first_message = i
                    break
                end
            end
            local archived = state.archived or {}
            local last_archived = archived[#archived]
            local handoff_boundary = (saved_blocks and saved_blocks[1] and saved_blocks[1].kind == "handoff")
                or (last_archived and last_archived.kind == "handoff")
            if not first_message and thread and thread.activeSnapshot then
                local saved = saved_blocks or conversation.restore { { snapshot = thread.activeSnapshot } }
                state.transcript.blocks = vim.list_extend(saved, state.transcript.blocks)
            elseif
                thread
                and thread.label
                and not handoff_boundary
                and handoff.has_context(archived, H.system_notification)
            then
                table.insert(state.transcript.blocks, first_message or 1, {
                    kind = "indicator",
                    text = "Switched to " .. thread.label,
                    harness_switch = true,
                    switch = true,
                })
            elseif
                method == "session/resume"
                and state.connection.protocol_version == 1
                and #state.transcript.blocks == 0
            then
                add_system "resumed session (agent does not replay history)"
            end
            if worker_links then
                state.transcript.blocks =
                    agents.restore_worker_links(state.transcript.blocks, worker_links, H.system_notification)
            end
        end

        local function on_attach_ok(result)
            restore_turns()
            result = type(result) == "table" and result or {}
            if type(result.configOptions) == "table" then state.config_options = result.configOptions end
            if type(result.availableCommands) == "table" then
                state.slash_items = slash_completion_items(result.availableCommands)
            end
            local function finish_attach()
                capture_turn_config_baseline()
                if thread and thread.label then state.turn_seq = 1 end
                set_activity(nil)
                machine().dispatch(state, "attach_ok")
                record_history(worker_links)
                local buf = ensure_buffer()
                local undolevels = vim.bo[buf].undolevels
                vim.bo[buf].undolevels = -1
                M.render()
                vim.bo[buf].undolevels = undolevels
                ui.undo_floor = undo_sequence(buf)
                ui.render_undo = {}
                if opts.focus then focus_prompt(false) end
                flush_prompts()
            end
            if type(opts.model) == "string" or type(opts.effort) == "string" then
                apply_start_config(opts, finish_attach)
            else
                finish_attach()
            end
        end

        local connection = state.connection
        local function send_attach(attempt)
            if not connection or state.connection ~= connection or not connection.job or state.session_id ~= id then
                return
            end
            request(method, {
                sessionId = id,
                cwd = state.cwd,
                mcpServers = state.mcp_servers,
            }, function(err, result)
                if state.session_id ~= id then return end
                if err and active_writer_error(err) and attempt < 8 then
                    vim.defer_fn(function() send_attach(attempt + 1) end, 400)
                    return
                end
                if err then
                    machine().dispatch(state, "fail")
                    set_activity(nil)
                    if unregister_view then unregister_view(id) end
                    state.session_id = nil
                    if thread then restore_turns() end
                    add_system(method .. " error: " .. H.json_text(err))
                    M.schedule_render()
                    return
                end
                on_attach_ok(result)
            end)
        end

        send_attach(1)
        return true
    end

    local function connection_exited(conn, code)
        if state.conversation and state.conn == "ready" then M.record_history() end
        state.exit_failed = code ~= 0
        elicitation().dismiss(state, "connection_exit")
        machine().dispatch(state, "exit")
        set_activity(nil)
        state.steer_inflight = nil
        steering.demote(state.prompt_queue)
        conn.pending = {}
        if conn.prompt then
            local turn = conn.prompt
            conn.prompt = nil
            turn.done { message = "Agent exited before completing the turn" }
        end
        for _, view in pairs(conn.views or {}) do
            if view.state ~= state and view.on_connection_exit then pcall(view.on_connection_exit) end
        end
        if code ~= 0 then
            local detail = #conn.stderr > 0 and (": " .. table.concat(conn.stderr, "\n")) or ""
            add_system("agent exited with code " .. tostring(code) .. detail)
        end
        if state.buf and vim.api.nvim_buf_is_valid(state.buf) then M.schedule_render() end
    end

    local function launch_connection(cmd, harness, switching, fail, initialized)
        local spec = config.find_harness(harness, cmd)
        if spec and spec.protocol_version ~= 1 and spec.protocol_version ~= 2 then
            return fail "protocol_version must be 1 or 2"
        end
        local conn = transport().new_connection(state, M)
        local on_line = transport().make_reader(function(line)
            local ok, msg = pcall(vim.json.decode, line)
            if not ok or type(msg) ~= "table" then return end
            if msg.method == nil and msg.id ~= nil then
                local callback = conn.pending[msg.id]
                conn.pending[msg.id] = nil
                if callback then callback(msg.error, msg.result) end
            elseif state.connection == conn then
                handle_message(conn, msg)
            elseif state.switching == conn then
                if msg.id ~= nil then
                    fail("destination requested " .. tostring(msg.method) .. " before session creation")
                else
                    table.insert(conn.startup_messages, msg)
                end
            end
        end)
        local on_err = transport().make_reader(function(line)
            table.insert(conn.stderr, line)
            if #conn.stderr > 100 then table.remove(conn.stderr, 1) end
        end)
        local init_settled = false
        local ready, env, revoke = pcall(bridge().job_env, state.token)
        if not ready then return fail("could not start Coterie bridge: " .. tostring(env)) end
        local ok, job = pcall(vim.fn.jobstart, cmd, {
            cwd = state.cwd,
            env = env,
            on_stdout = function(_, data) on_line(data) end,
            on_stderr = function(_, data) on_err(data) end,
            on_exit = function(_, code)
                revoke()
                conn.job = nil
                if state.switching == conn then
                    fail("destination exited during startup: " .. table.concat(conn.stderr, "\n"))
                elseif state.connection == conn then
                    if not init_settled then
                        init_settled = true
                        conn.pending = {}
                        local detail = #conn.stderr > 0 and (": " .. table.concat(conn.stderr, "\n")) or ""
                        fail("agent exited before initialization (code " .. code .. ")" .. detail)
                    else
                        connection_exited(conn, code)
                    end
                end
            end,
        })
        if not ok or job <= 0 then
            revoke()
            fail("could not start the ACP agent: " .. tostring(job))
            return
        end
        conn.job = job
        if switching then
            conn.harness = harness
            state.switching = conn
            state._on_change()
            M.schedule_render()
        else
            state.connection = conn
        end
        conn.subagent_tool_call_id = spec and spec.subagent_tool_call_id
        local info = { name = "nvim-acp", version = "0.1" }
        local params = spec and spec.protocol_version == 2 and v2.initialize(info, spec.client_meta)
            or {
                protocolVersion = 1,
                clientCapabilities = {
                    _meta = spec and spec.client_meta,
                    elicitation = { form = vim.empty_dict() },
                    session = {
                        compaction = vim.empty_dict(),
                        notices = vim.empty_dict(),
                        promptSuggestions = vim.empty_dict(),
                        cursors = vim.empty_dict(),
                        rewind = vim.empty_dict(),
                    },
                    subagents = vim.empty_dict(),
                    plan = vim.empty_dict(),
                },
                clientInfo = info,
            }
        transport().request(conn, "initialize", params, function(err, result)
            init_settled = true
            if err or type(result) ~= "table" then
                fail("initialize error: " .. H.json_text(err or result))
                return
            end
            if result.protocolVersion == 2 and params.protocolVersion == 2 then
                conn.protocol_version = 2
                v2.normalize(result)
            elseif result.protocolVersion ~= nil and result.protocolVersion ~= 1 then
                return fail("unsupported ACP version: " .. tostring(result.protocolVersion))
            end
            initialized(conn, result)
        end)
        return conn
    end

    local function create_remote_session(conn, servers, callback)
        transport().request(conn, "session/new", {
            cwd = state.cwd,
            mcpServers = servers or {},
        }, function(err, result)
            if
                not err and (type(result) ~= "table" or type(result.sessionId) ~= "string" or result.sessionId == "")
            then
                err = "agent returned no session ID"
            end
            callback(err, result)
        end)
    end

    local function supports_session_fork(caps)
        local sc = type(caps) == "table" and type(caps.sessionCapabilities) == "table" and caps.sessionCapabilities
            or {}
        return sc.fork ~= nil and sc.fork ~= false and sc.fork ~= vim.NIL
    end

    -- Forking without a cursorId: the agent copies its latest history. The
    -- caller blocks forks while the source turn is running.
    local function fork_remote_session(conn, servers, source_id, callback)
        transport().request(conn, "session/fork", {
            sessionId = source_id,
            cwd = state.cwd,
            mcpServers = servers or {},
        }, function(err, result)
            if
                not err and (type(result) ~= "table" or type(result.sessionId) ~= "string" or result.sessionId == "")
            then
                err = "agent returned no session ID"
            end
            callback(err, result)
        end)
    end

    function M.prepare(opts)
        if closed or transport_job() then return false end
        opts = opts or {}
        local cmd = opts.cmd or vim.g.acp_cmd
        if not cmd and opts.harness then cmd = harness_command(opts.harness) end
        if type(cmd) == "string" then cmd = vim.fn.split(cmd) end
        if type(cmd) ~= "table" or #cmd == 0 then
            local msg = "no ACP harness selected; use :Coterie"
            if opts.on_error then
                opts.on_error(msg)
            else
                vim.notify("ACP: " .. msg, vim.log.levels.WARN)
            end
            return false
        end
        draft_opts = vim.tbl_extend("force", {}, opts)
        draft_opts.cmd = cmd
        draft_opts.show = false
        draft_opts.focus = false
        pending_model = opts.model
        pending_effort = opts.effort
        ui.adopt_existing_buf = false
        state.cmd = cmd
        state.name = opts.name or state.name
        state.harness = opts.harness or state.harness
        state.parent_address = opts.parent_address
        state.parent_token = opts.parent_token
        state.read_only = false
        state.child_uri = nil
        state.parent_controller = nil
        state.parent_session_id = nil
        state.depth = 0
        state.subagent_error = nil
        state.replayed = nil
        state.subagent_capabilities = nil
        state.subagent_description = nil
        state.exit_failed = nil
        set_cwd(opts.cwd)
        state.session_id = nil
        state.session_title = type(opts.title) == "string" and opts.title ~= "" and opts.title or nil
        state.agent_info = nil
        state.agent_capabilities = nil
        state.steering_supported = false
        state.connection = nil
        state.switching = nil
        state.handoff = nil
        state.view = nil
        state._question_manager = nil
        clear_all_images()
        state.conversation = nil
        state.archived = {}
        session_state.reset_transcript(state)
        state.prompt_queue = {}
        state.updated_at = os.time()
        state.started_at = os.time()
        state.verbosity = config.verbosity()
        state.show_diffs = config.show_edit_diffs()
        reset_editor()
        state.conn = "idle"
        state.turn = "idle"
        state.editor = "composer"
        state.status = "idle"
        state.loading = false
        state.prompt_in_flight = false
        state._on_change()
        if opts.show ~= false then
            if show_buffer() then
                M.render()
                if opts.focus then focus_prompt(false) end
            end
        end
        if not opts.on_init then M.schedule_render() end
        return true
    end

    ---@param opts? Coterie.StartOptions
    ---@return boolean
    function M.start(opts)
        if closed then return false end
        opts = opts or {}
        local was_draft = is_draft()
        if was_draft then opts = vim.tbl_extend("force", {}, draft_opts or {}, opts) end
        if transport_job() then return true end
        if type(opts.id) == "string" and opts.id ~= "" then state.token = opts.id end
        if opts.buffer ~= nil then
            if type(opts.buffer) ~= "number" or not vim.api.nvim_buf_is_valid(opts.buffer) then return false end
            if state.buf and vim.api.nvim_buf_is_valid(state.buf) and state.buf ~= opts.buffer then return false end
            state.buf = opts.buffer
            ui.adopt_existing_buf = true
        else
            ui.adopt_existing_buf = false
        end
        local cmd = opts.cmd or vim.g.acp_cmd
        if not cmd and opts.harness then cmd = harness_command(opts.harness) end
        if type(cmd) == "string" then cmd = vim.fn.split(cmd) end
        if type(cmd) ~= "table" or #cmd == 0 then
            machine().dispatch(state, "fail")
            local msg = "no ACP harness selected; use :Coterie"
            if opts.on_error then
                opts.on_error(msg)
            else
                vim.notify("ACP: " .. msg, vim.log.levels.WARN)
            end
            return false
        end
        draft_opts = nil
        pending_model = opts.model
        pending_effort = opts.effort
        state.cmd = cmd
        state.name = opts.name or state.name
        state.harness = opts.harness or state.harness
        state.parent_address = opts.parent_address
        elicitation().dismiss(state, "start", { action = "decline", forget = true })
        state._question_manager = nil
        state.view = nil
        state.connection = nil
        state.handoff = nil
        state.read_only = false
        state.child_uri = nil
        state.parent_controller = nil
        state.parent_session_id = nil
        state.depth = 0
        state.subagent_error = nil
        state.replayed = nil
        state.subagent_capabilities = nil
        state.subagent_description = nil
        state.parent_token = opts.parent_token
        state.exit_failed = nil
        set_cwd(opts.cwd)
        state.session_id = nil
        state.session_title = nil
        state.agent_info = nil
        state.agent_capabilities = nil
        state.steering_supported = false
        clear_all_images()
        transcript_snapshot_name = type(opts.resume) == "table"
                and type(opts.resume.transcript) == "string"
                and opts.resume.transcript
            or nil
        if type(opts.handoff) == "table" and not opts.resume then
            local hblock = {
                kind = "handoff",
                from = opts.handoff.from,
                to = opts.handoff.to,
                source_uri = opts.handoff.source_uri,
                status = "completed",
                text = opts.handoff.text,
                path = opts.handoff.path,
            }
            local ok_snap, snap = pcall(conversation.archive, { hblock })
            state.conversation = {
                segments = {},
                pendingHandoff = opts.handoff,
                activeSnapshot = ok_snap and snap or nil,
            }
            state.archived = {}
            session_state.reset_transcript(state, { hblock })
            if type(opts.title) == "string" and opts.title ~= "" then state.session_title = opts.title end
        elseif type(opts.fork) == "table" and not opts.resume then
            local snapshot = opts.fork.snapshot
            state.conversation = {
                segments = {},
                activeSnapshot = snapshot,
                label = opts.fork.label,
            }
            state.archived = {}
            session_state.reset_transcript(state, snapshot and conversation.restore { { snapshot = snapshot } } or {})
            if type(opts.title) == "string" and opts.title ~= "" then state.session_title = opts.title end
        else
            state.conversation = type(opts.resume) == "table" and opts.resume.conversation or nil
            local thread = state.conversation
            state.archived = conversation.restore(thread and thread.segments)
            local snapshot = thread and thread.activeSnapshot
            session_state.reset_transcript(state, snapshot and conversation.restore { { snapshot = snapshot } })
            if type(opts.title) == "string" and opts.title ~= "" and not opts.resume then
                state.session_title = opts.title
            end
        end
        state.prompt_queue = {}
        state.updated_at = os.time()
        state.started_at = os.time()
        reset_editor()
        if was_draft and state.buf and vim.api.nvim_buf_is_valid(state.buf) then name_buffer() end
        machine().dispatch(state, "start")
        set_activity(nil)

        if opts.name and opts.show == false then ensure_buffer() end
        if opts.show ~= false then
            if show_buffer() then
                M.render()
                if opts.focus then focus_prompt(false) end
            end
        end
        if not opts.on_init then M.schedule_render() end

        state.mcp_servers = opts.mcp_servers or {}
        local function fail(msg)
            machine().dispatch(state, "fail")
            if opts.on_error then
                opts.on_error(msg)
            else
                add_system(msg)
            end
        end
        local connection = launch_connection(cmd, opts.harness, false, fail, function(conn, result)
            state.agent_info = result and result.agentInfo or nil
            state.agent_capabilities = result and result.agentCapabilities or nil
            state.steering_supported = steering.supported(result) or steering.supported(state.agent_capabilities)
            if opts.on_init then
                opts.on_init()
                return
            end
            if opts.resume then
                M.attach_session(opts.resume, {
                    focus = opts.focus,
                    model = opts.model,
                    effort = opts.effort,
                })
                return
            end
            local function adopt_session(result2, agent_forked)
                state.session_id = result2 and result2.sessionId
                state.config_options = (result2 and result2.configOptions) or {}
                state.slash_items = slash_completion_items(result2 and result2.availableCommands)
                machine().dispatch(state, "session_created")
                if register_view and state.session_id then register_view(state.session_id) end
                local thread = state.conversation
                if thread then
                    if agent_forked then
                        thread.pendingHandoff = nil
                    elseif type(opts.fork) == "table" and type(opts.fork.context) == "table" then
                        thread.pendingHandoff = opts.fork.context
                    end
                end
                record_history()
                M.schedule_render()
                apply_start_config(opts, function()
                    machine().dispatch(state, "configure_done")
                    capture_turn_config_baseline()
                    pending_model, pending_effort = nil, nil
                    M.schedule_render()
                    if type(opts.on_ready) == "function" then pcall(opts.on_ready) end
                    flush_prompts()
                    M.list_sessions()
                end)
            end
            local function seed_new_session()
                create_remote_session(conn, state.mcp_servers, function(err2, result2)
                    if err2 then
                        fail("session/new error: " .. H.json_text(err2))
                        return
                    end
                    adopt_session(result2, false)
                end)
            end
            if type(opts.fork) == "table" and type(opts.fork.sessionId) == "string" and opts.fork.sessionId ~= "" then
                if supports_session_fork(state.agent_capabilities) then
                    fork_remote_session(conn, state.mcp_servers, opts.fork.sessionId, function(err2, result2)
                        if err2 then
                            add_system("session/fork failed; seeded copy started: " .. H.json_text(err2))
                            seed_new_session()
                            return
                        end
                        adopt_session(result2, true)
                    end)
                else
                    seed_new_session()
                end
                return
            end
            seed_new_session()
        end)
        return connection ~= nil
    end

    local function attachment_target()
        local edit = state.inline_edit
        local buf = state.buf
        local current = buf and vim.api.nvim_get_current_buf() == buf
        local draft = current and draft_has_cursor(buf)
        if edit and not (edit.block and edit.block.kind == "question") and current and not draft then
            edit.attachments = edit.attachments or {}
            return edit.attachments, edit
        end
        if not edit and current and not draft then
            local item = queued_item_at_cursor()
            if item then
                item.attachments = item.attachments or {}
                return item.attachments, nil, item
            end
        end
        return state.attachments, nil
    end

    function M.attach_image_data(mime, data)
        if state.rewind_pending then return false end
        if not mime or not data or data == "" then
            add_system "empty image"
            return false
        end
        if not supports_images() then
            add_system "agent does not support image prompts"
            return false
        end
        local attachments, edit, queued_item = attachment_target()
        table.insert(attachments, {
            mime = mime,
            raw = data,
            data = vim.base64.encode(data),
            bytes = #data,
        })
        if edit then
            edit.attachments_changed = true
        elseif not queued_item and vim.api.nvim_get_current_buf() == state.buf and draft_has_cursor(state.buf) then
            ui.reveal_attachments_win = vim.api.nvim_get_current_win()
        end
        update_input_decorations()
        M.schedule_render()
        return true
    end

    function M.paste_image()
        local mime, data = clipboard_image()
        if not mime then return false end
        return M.attach_image_data(mime, data)
    end

    function M.paste_clipboard()
        local buf = state.buf
        if
            state.rewind_pending
            or vim.api.nvim_get_current_buf() ~= buf
            or (not draft_has_cursor(buf) and not in_inline_edit(buf) and queued_item_at_cursor() == nil)
        then
            return
        end
        local mime, data = clipboard_image()
        if mime and supports_images() then return M.attach_image_data(mime, data) end
        local text = vim.fn.getreg "+"
        if text ~= "" then
            sync_editability(buf)
            return vim.api.nvim_paste(text, true, -1)
        end
        if mime then return M.attach_image_data(mime, data) end
    end

    function M.clear_attachments()
        if state.rewind_pending then return false end
        clear_pending_images(state.attachments)
        state.attachments = {}
        update_input_decorations()
        M.schedule_render()
        return true
    end

    function M.attach_image_file(path)
        if not path or path == "" then return M.paste_image() end
        local mime = images.mime_for_path(tostring(path))
        if not mime then
            add_system("unsupported image type: " .. tostring(path))
            return false
        end
        local f = io.open(path, "rb")
        if not f then
            add_system("cannot read image: " .. tostring(path))
            return false
        end
        local data = f:read "*a" or ""
        f:close()
        return M.attach_image_data(mime, data)
    end

    local function match_option_choice(choices, target)
        local needle = tostring(target)
        for _, item in ipairs(choices) do
            if tostring(item.value) == needle or (item.name ~= nil and tostring(item.name) == needle) then
                return item
            end
        end
        local lower = needle:lower()
        for _, item in ipairs(choices) do
            if tostring(item.value):lower() == lower or (item.name ~= nil and tostring(item.name):lower() == lower) then
                return item
            end
        end
    end

    local function select_config_option(opt, value, label, on_unknown)
        local choices = H.option_choices(opt)
        if #choices == 0 then
            vim.notify("ACP: no choices available for " .. label, vim.log.levels.WARN)
            return false
        end
        local id = H.option_id(opt)
        if not value or value == "" then
            local job, session_id = transport_job(), state.session_id
            local ordered = {}
            if opt.currentValue ~= nil then
                for _, item in ipairs(choices) do
                    if item.value == opt.currentValue then ordered[#ordered + 1] = item end
                end
            end
            for _, item in ipairs(choices) do
                if item.value ~= opt.currentValue then ordered[#ordered + 1] = item end
            end
            vim.ui.select(ordered, {
                prompt = opt.name or label,
                format_item = function(item)
                    local name = tostring(item.name or item.value)
                    if item.description and item.description ~= "" then
                        name = name .. " — " .. tostring(item.description)
                    end
                    if item.value == opt.currentValue then name = name .. " (current)" end
                    return name
                end,
            }, function(item)
                if item and transport_job() == job and state.session_id == session_id then
                    M.set_config_option(id, item.value)
                end
            end)
            return true
        end
        local item = match_option_choice(choices, value)
        if item then return M.set_config_option(id, item.value) end
        local message = "unknown " .. label .. ": " .. tostring(value) .. " (use :Coterie " .. label .. " to pick)"
        if on_unknown then
            on_unknown(message)
        else
            vim.notify("ACP: " .. message, vim.log.levels.WARN)
        end
        return false
    end

    ---@param on_result? Coterie.ConfigCallback
    function M.set_config_option(config_id, value, on_result)
        if state.switching then
            local message = "wait for the harness switch before changing settings"
            vim.notify("ACP: " .. message, vim.log.levels.WARN)
            return false
        end
        if state.handoff then
            vim.notify("ACP: wait for the handoff before changing settings", vim.log.levels.WARN)
            return false
        end
        if state.read_only then
            vim.notify("ACP: subagent sessions are read-only", vim.log.levels.WARN)
            return false
        end
        if not transport_job() or not state.session_id then
            add_system "no active session"
            return false
        end
        local opt = find_config_option(nil, config_id)
        local prev_value = opt and opt.currentValue
        state.config_seq = state.config_seq + 1
        local seq = state.config_seq
        local job, session_id = transport_job(), state.session_id
        if opt and not on_result then
            opt.currentValue = value
            if state.buf and vim.api.nvim_buf_is_valid(state.buf) then sync_winbar(state.buf) end
            M.schedule_render()
        end
        local params = {
            sessionId = session_id,
            configId = config_id,
            value = value,
        }
        if type(value) == "boolean" then params.type = "boolean" end
        local request_id = request("session/set_config_option", params, function(err, result)
            if transport_job() ~= job or state.session_id ~= session_id then
                if on_result then on_result "The ACP session changed before responding." end
                return
            end
            if err then
                if on_result then
                    on_result("Config change rejected: " .. H.json_text(err))
                    return
                end
                if seq == state.config_seq and opt and opt.currentValue == value then
                    opt.currentValue = prev_value
                    if state.buf and vim.api.nvim_buf_is_valid(state.buf) then sync_winbar(state.buf) end
                end
                add_system("set_config_option error: " .. H.json_text(err))
                M.schedule_render()
                return
            end
            local options = type(result) == "table" and result.configOptions or nil
            if seq == state.config_seq and type(options) == "table" then
                state.config_options = options
                if state.buf and vim.api.nvim_buf_is_valid(state.buf) then sync_winbar(state.buf) end
            end
            M.schedule_render()
            if on_result then on_result(nil, options) end
        end)
        if on_result then return true, request_id end
        return true
    end

    local function set_model_and_effort(model_opt, model_item, effort_opt, effort_item)
        return M.set_config_option(H.option_id(model_opt), model_item.value, function(err)
            if err then
                vim.notify("ACP: " .. err, vim.log.levels.WARN)
                return
            end
            M.set_config_option(H.option_id(effort_opt), effort_item.value, function(effort_err)
                if effort_err then vim.notify("ACP: " .. effort_err, vim.log.levels.WARN) end
            end)
        end)
    end

    local function set_draft_model(value)
        pending_model = value
        if draft_opts then draft_opts.model = value end
        if state.buf and vim.api.nvim_buf_is_valid(state.buf) then sync_winbar(state.buf) end
        M.schedule_render()
        return true
    end

    local function set_draft_effort(value)
        pending_effort = value
        if draft_opts then draft_opts.effort = value end
        if state.buf and vim.api.nvim_buf_is_valid(state.buf) then sync_winbar(state.buf) end
        M.schedule_render()
        return true
    end

    function M.set_model(model)
        if is_draft() then
            local value = type(model) == "string" and vim.trim(model) or ""
            if value ~= "" then return set_draft_model(value) end
            local choices = registry().harness_choices(state.harness).model
            if not choices or #choices == 0 then
                vim.notify("ACP: no known model choices for " .. tostring(state.harness), vim.log.levels.WARN)
                return false
            end
            vim.ui.select(choices, {
                prompt = "Model",
                format_item = function(item) return tostring(item.name or item.value) end,
            }, function(item)
                if item then set_draft_model(tostring(item.value)) end
            end)
            return true
        end
        local opt = model_option()
        if not opt then
            vim.notify("ACP: agent does not advertise a model option", vim.log.levels.WARN)
            return false
        end
        local function select()
            return select_config_option(
                opt,
                model,
                "model",
                function(message) vim.api.nvim_echo({ { "ACP: " .. message } }, true, { err = true }) end
            )
        end
        if type(model) ~= "string" or vim.trim(model) == "" or match_option_choice(H.option_choices(opt), model) then
            return select()
        end
        -- "<model> <effort>": longest prefix matching a model wins, so model
        -- names containing spaces still work without an effort.
        local tokens = vim.split(vim.trim(model), "%s+")
        local effort_opt = reasoning_option()
        local bad_effort
        for i = #tokens - 1, 1, -1 do
            local model_item = match_option_choice(H.option_choices(opt), table.concat(tokens, " ", 1, i))
            if model_item then
                local suffix = table.concat(tokens, " ", i + 1)
                local effort_item = effort_opt and match_option_choice(H.option_choices(effort_opt), suffix)
                if effort_item then return set_model_and_effort(opt, model_item, effort_opt, effort_item) end
                bad_effort = bad_effort or suffix
            end
        end
        if bad_effort then
            if effort_opt then
                vim.notify(
                    "ACP: unknown effort: " .. bad_effort .. " (use :Coterie effort to pick)",
                    vim.log.levels.WARN
                )
            else
                vim.notify("ACP: agent does not advertise an effort option", vim.log.levels.WARN)
            end
            return false
        end
        return select()
    end

    function M.request_model(model, reply)
        if state.read_only then return reply("Subagent sessions are read-only.", true) end
        local conn = state.connection
        if state.switching or state.handoff or not conn or not conn.job or not state.session_id or state.loading then
            return reply("The ACP session is not ready to change models.", true)
        end
        local opt = model_option()
        local id = H.option_id(opt)
        if not id then return reply("The harness does not advertise an ACP model option.", true) end
        local choice = H.resolve_option_choice(opt, model)
        if not choice then return reply("Model is not available: " .. model, true) end

        local timer
        local function finish(message, is_error)
            if timer and not timer:is_closing() then
                timer:stop()
                timer:close()
            end
            reply(message, is_error)
        end
        local sent, request_id = M.set_config_option(id, choice.value, function(err, options)
            if err then return finish(err, true) end
            local accepted = "Harness accepted the request for " .. tostring(choice.value) .. ". "
            for _, updated in ipairs(type(options) == "table" and options or {}) do
                if H.option_id(updated) == id and updated.currentValue ~= nil and updated.currentValue ~= vim.NIL then
                    if updated.currentValue == choice.value then
                        return finish("Harness reports model " .. tostring(choice.value) .. " configured.", false)
                    end
                    return finish(
                        accepted
                            .. "It reports model "
                            .. tostring(updated.currentValue)
                            .. " still configured. The change may be deferred.",
                        false
                    )
                end
            end
            finish(accepted .. "The requested model is unconfirmed and the change may be deferred.", false)
        end)
        if not sent or not request_id then return finish("Could not request the model change.", true) end
        timer = vim.defer_fn(function()
            transport().cancel_request(conn, request_id)
            finish("Timed out waiting for the harness. The model change is unconfirmed.", true)
        end, 15000)
        return choice.value
    end

    function M.set_reasoning(level)
        if is_draft() then
            local value = type(level) == "string" and vim.trim(level) or ""
            if value ~= "" then return set_draft_effort(value) end
            local choices = registry().harness_choices(state.harness, pending_model).effort
                or registry().harness_choices(state.harness).effort
            if not choices or #choices == 0 then
                vim.notify("ACP: no known effort choices for " .. tostring(state.harness), vim.log.levels.WARN)
                return false
            end
            vim.ui.select(choices, {
                prompt = "Effort",
                format_item = function(item) return tostring(item.name or item.value) end,
            }, function(item)
                if item then set_draft_effort(tostring(item.value)) end
            end)
            return true
        end
        local opt = reasoning_option()
        if not opt then
            vim.notify("ACP: agent does not advertise an effort option", vim.log.levels.WARN)
            return false
        end
        return select_config_option(opt, level, "effort")
    end

    function M.cycle_reasoning(step)
        if is_draft() then
            local choices = registry().harness_choices(state.harness, pending_model).effort
                or registry().harness_choices(state.harness).effort
            if not choices or #choices < 2 then
                vim.notify("ACP: reasoning level cannot be changed", vim.log.levels.WARN)
                return false
            end
            local idx
            for i, item in ipairs(choices) do
                if tostring(item.value) == pending_effort then
                    idx = i
                    break
                end
            end
            step = step or 1
            local next_idx = idx and (((idx - 1 + step) % #choices) + 1) or (step < 0 and #choices or 1)
            return set_draft_effort(tostring(choices[next_idx].value))
        end
        local opt = reasoning_option()
        if not opt then
            vim.notify("ACP: agent does not advertise a reasoning option", vim.log.levels.WARN)
            return false
        end
        local choices = H.option_choices(opt)
        if #choices < 2 then
            vim.notify("ACP: reasoning level cannot be changed", vim.log.levels.WARN)
            return false
        end
        step = step or 1
        local idx
        for i, item in ipairs(choices) do
            if item.value == opt.currentValue then
                idx = i
                break
            end
        end
        local next_idx = idx and (((idx - 1 + step) % #choices) + 1) or (step < 0 and #choices or 1)
        return M.set_config_option(H.option_id(opt), choices[next_idx].value)
    end

    ---@param text string?
    ---@param attachments? Coterie.Attachment[]
    ---@param opts? { steer?: boolean, from_agent?: string, on_steer_settled?: fun(outcome: "steered"|"sent"|"queued") }
    ---@return Coterie.Prompt? item Nil when the session cannot accept the message.
    function M.submit_message(text, attachments, opts)
        if state.switching then
            vim.notify("ACP: wait for the harness switch before sending", vim.log.levels.WARN)
            return nil
        end
        if state.handoff then
            vim.notify("ACP: wait for the handoff to finish before sending", vim.log.levels.WARN)
            return nil
        end
        if state.rewind_pending then return nil end
        if state.read_only then
            vim.notify("ACP: subagent sessions are read-only", vim.log.levels.WARN)
            return nil
        end
        local has_images = attachments and #attachments > 0
        if has_images and not supports_images() then
            vim.notify(
                "ACP: this harness does not accept images. Remove the attachment before sending.",
                vim.log.levels.WARN
            )
            return nil
        end
        if state.conversation and (state.status == "dead" or state.status == "error") then
            vim.notify("ACP: resume this conversation before sending", vim.log.levels.WARN)
            return nil
        end
        if (not text or text == "") and not has_images then return nil end
        text = text or ""
        pcall(require("acp.inbox").wake, {
            id = state.token,
            session_id = state.session_id,
            harness = state.harness,
        })
        if not transport_job() and not M.start(draft_opts or { cmd = state.cmd, cwd = state.cwd }) then return nil end
        ---@type Coterie.Prompt
        local item = {
            text = text,
            attachments = attachments,
            from_agent = opts and opts.from_agent or nil,
            on_steer_settled = opts and opts.on_steer_settled or nil,
        }
        local steer = opts
            and opts.steer
            and state.turn == "running"
            and state.steering_supported
            and elicitation().summary(state).pending == 0
            and (#state.prompt_queue == 0 or steering.is_pending(state.prompt_queue[#state.prompt_queue]))
        if steer then item.steer_state = "pending" end
        table.insert(state.prompt_queue, item)
        if steer then
            M._pump_steering()
        else
            item.on_steer_settled = nil
            flush_prompts()
        end
        if #state.prompt_queue > 0 then
            M.schedule_render()
            if item.from_agent then state._on_change() end
        end
        return item
    end

    local function drainable_peer_item(item)
        if type(item) ~= "table" or not item.from_agent or item.steer_state then return false end
        if item.attachments and #item.attachments > 0 then return false end
        local editing_queue = (state.inline_edit and state.inline_edit.queue_item) or ui.insert_queue
        if editing_queue and editing_queue == item then return false end
        return true
    end

    function M.has_peer_messages()
        return state.turn == "running"
            and elicitation().summary(state).pending == 0
            and drainable_peer_item(state.prompt_queue[1])
    end

    function M.drain_peer_messages()
        if not M.has_peer_messages() then return end
        local drained = {}
        local reply = state.transcript.turn_reply
        close_tail_agent()
        while drainable_peer_item(state.prompt_queue[1]) do
            local item = table.remove(state.prompt_queue, 1)
            item.delivered = true
            item.reply, item.reply_revision = reply, reply and reply.revision
            drained[#drained + 1] = item.text
            table.insert(state.transcript.blocks, { kind = "user", text = item.text, local_prompt = true })
        end
        state.updated_at = os.time()
        record_history()
        M.schedule_render()
        state._on_change()
        return drained
    end

    function M.ask(text, attachments) return M.submit_message(text, attachments) ~= nil end

    function M.prompt(text) return M.ask(text) end

    function M.cancel_question()
        local mgr = state._question_manager
        if mgr and mgr:cancel_active() then return true end
        vim.notify("ACP: no pending question", vim.log.levels.INFO)
        return false
    end

    function M.decline_question()
        local mgr = state._question_manager
        if mgr and mgr:decline_active() then return true end
        vim.notify("ACP: no pending question", vim.log.levels.INFO)
        return false
    end

    function M.cancel_handoff()
        if state.handoff and type(state.handoff.cancel) == "function" then return state.handoff.cancel() end
        return false
    end

    function M.cancel()
        if state.read_only then
            local caps = state.subagent_capabilities
            if not (type(caps) == "table" and caps.cancel ~= nil and caps.cancel ~= vim.NIL) then
                vim.notify("ACP: this subagent does not allow cancellation", vim.log.levels.WARN)
                return false
            end
        end
        if transport_job() and state.session_id then
            notify("session/cancel", { sessionId = state.session_id })
            machine().dispatch(state, "cancel_requested")
            return true
        end
        return false
    end

    local function stop_job(job, wait_ms)
        if not job or job <= 0 then return end
        pcall(vim.fn.jobstop, job)
        if wait_ms and wait_ms > 0 then
            local ok, result = pcall(vim.fn.jobwait, { job }, wait_ms)
            if ok and type(result) == "table" and result[1] == -1 then
                local pid = vim.fn.jobpid(job)
                if type(pid) == "number" and pid > 0 then pcall(uv.kill, pid, "sigkill") end
                pcall(vim.fn.jobwait, { job }, 500)
            end
        end
    end

    local function supports_session_close()
        local caps = state.agent_capabilities
        local sc = type(caps) == "table" and type(caps.sessionCapabilities) == "table" and caps.sessionCapabilities
        return type(sc) == "table" and sc.close ~= nil and sc.close ~= false and sc.close ~= vim.NIL
    end

    ---@param source Coterie.Connection
    local function adopt_session(source, conn, init, result, cmd, servers, thread)
        local source_id, close_source = state.session_id, supports_session_close()
        state.archived = state.archived or {}
        for _, block in ipairs(state.transcript.blocks) do
            block.rewind_cursor = nil
            state.archived[#state.archived + 1] = block
        end
        session_state.reset_transcript(state)
        -- The draft and its marks survive a switch. Rebuild the transcript rows.
        reset_rows()
        elicitation().dismiss(state, "switch", { forget = true })
        state._question_manager = nil
        state.conversation, state.switching = thread, nil
        state.connection = conn
        state.cmd, state.harness, state.mcp_servers = cmd, conn.harness, servers
        state.agent_info, state.agent_capabilities = init.agentInfo, init.agentCapabilities
        state.steering_supported = steering.supported(init) or steering.supported(init.agentCapabilities)
        state.session_id, state.session_title = result.sessionId, nil
        state.config_options = result.configOptions or {}
        state.slash_items = slash_completion_items(result.availableCommands)
        register_view(state.session_id)
        capture_turn_config_baseline()

        for _, child_view in pairs(source.views) do
            if child_view.state ~= state then pcall(child_view.on_connection_exit) end
        end
        source.pending, source.views = {}, {}
        if close_source then
            local function stop_source() stop_job(source.job) end
            transport().request(source, "session/close", { sessionId = source_id }, stop_source)
            vim.defer_fn(stop_source, 3000)
        else
            stop_job(source.job)
        end
    end

    local function handoff_warn(reason)
        vim.notify("ACP: " .. reason, vim.log.levels.WARN)
        return false
    end

    local function handoff_blocked(source)
        if closed or state.read_only or not state.session_id then return "handoff from an active root session" end
        if state.status ~= "ready" or state.prompt_in_flight then return "wait for the current turn to finish" end
        if #state.prompt_queue > 0 or state.steer_inflight then return "wait for queued prompts to finish" end
        if state.inline_edit or state.rewind_pending then return "finish the current edit or rewind" end
        if elicitation().summary(state).pending > 0 then return "answer the pending question first" end
        if next(state.transcript.background_tasks) then return "wait for background work to finish" end
        if state.connection ~= source then return "source session changed" end
        for _, child_view in pairs(source.views) do
            if child_view.state ~= state then
                local info = child_view.controller.agent_info()
                if info.working or info.requires_action or info.questions.pending > 0 then
                    return "wait for the active subagent"
                end
            end
        end
    end

    local function request_handoff(source, opts, on_ready)
        local old_harness = harness_name()
        local dest = opts.to or old_harness
        local block = {
            kind = "handoff",
            from = old_harness,
            to = dest,
            status = "in_progress",
            text = "",
        }
        table.insert(state.transcript.blocks, block)
        local h = {
            destination = dest,
            source = source,
            session_id = state.session_id,
            block = block,
            text = "",
            timer = nil,
        }
        state.handoff = h
        set_activity "thinking"
        state._on_change()
        M.schedule_render()

        local function cleanup_failed(message, level)
            if state.handoff ~= h then return false end
            state.handoff = nil
            stop_handoff_timer(h.timer)
            h.timer = nil
            for i = #state.transcript.blocks, 1, -1 do
                if state.transcript.blocks[i] == block then
                    table.remove(state.transcript.blocks, i)
                    break
                end
            end
            set_activity(nil)
            state._on_change()
            M.schedule_render()
            if message then vim.notify("ACP: " .. message, level or vim.log.levels.WARN) end
            return false
        end

        local function cancel_handoff(message, level)
            if state.handoff ~= h then return false end
            transport().cancel_request(source, h.request_id)
            source.prompt = nil
            if state.session_id then notify("session/cancel", { sessionId = state.session_id }) end
            return cleanup_failed(message, level)
        end
        h.cancel = function() return cancel_handoff("handoff cancelled", vim.log.levels.INFO) end

        h.timer = vim.defer_fn(function()
            if state.handoff ~= h then return end
            cancel_handoff "handoff timed out; cancelled"
        end, 180000)

        h.request_id = request("session/prompt", {
            sessionId = state.session_id,
            prompt = {
                {
                    type = "text",
                    text = handoff.prompt {
                        same_harness = opts.same_harness == true,
                        focus = opts.focus,
                    },
                },
            },
        }, function(err, result)
            if state.handoff ~= h then return end
            stop_handoff_timer(h.timer)
            h.timer = nil
            if err then return cleanup_failed("handoff failed: " .. H.json_text(err)) end
            local stop_reason = type(result) == "table" and result.stopReason or nil
            if stop_reason == "cancelled" or stop_reason == "canceled" then
                return cleanup_failed("handoff cancelled", vim.log.levels.INFO)
            end
            local text = handoff.strip_fence(h.text)
            if text == "" then return cleanup_failed "the agent returned an empty handoff; cancelled" end
            local reason_now = handoff_blocked(source)
            if reason_now then return cleanup_failed(reason_now) end
            local count = #((state.conversation and state.conversation.segments) or {})
            for _, b in ipairs(state.transcript.blocks) do
                if b.kind == "handoff" and b.status == "completed" then count = count + 1 end
            end
            local seq = count + 1
            local ok, path = pcall(handoff.write, state.token, seq, text)
            if not ok then return cleanup_failed("could not save the handoff: " .. tostring(path)) end
            block.status = "completed"
            block.text = text
            block.path = path
            state.handoff = nil
            set_activity(nil)
            state._on_change()
            M.schedule_render()
            on_ready {
                text = text,
                path = path,
                from = old_harness,
                to = dest,
                block = block,
            }
        end)
        return true
    end

    function M.create_handoff(opts, on_done)
        opts = type(opts) == "table" and opts or {}
        local source = state.connection
        if not source then return handoff_warn "handoff from an active root session" end
        local reason = handoff_blocked(source)
        if reason then return handoff_warn(reason) end
        if state.switching then return handoff_warn "a harness switch is already in progress" end
        if state.handoff then return handoff_warn "wait for the handoff to finish" end
        if not handoff.has_context(conversation.blocks(state), H.system_notification) then
            return handoff_warn "nothing to hand off yet"
        end
        local old_harness = harness_name()
        local target_harness = opts.harness or old_harness
        local same_harness = target_harness == old_harness
        return request_handoff(source, {
            to = target_harness,
            same_harness = same_harness,
            focus = opts.focus,
        }, function(result)
            record_history()
            local buf_uri = type(state.buf) == "number"
                    and vim.api.nvim_buf_is_valid(state.buf)
                    and vim.api.nvim_buf_get_name(state.buf)
                or nil
            if type(buf_uri) ~= "string" or not buf_uri:match "^acp://%S+$" then
                buf_uri = agents.buffer_name(M.agent_info())
            end
            on_done {
                text = result.text,
                path = result.path,
                from = result.from,
                to = result.to,
                source_uri = buf_uri,
                cwd = state.cwd,
                model = same_harness and H.option_text(model_option()) or nil,
                effort = same_harness and H.option_text(reasoning_option()) or nil,
                title = state.session_title,
                block = result.block,
            }
        end)
    end

    function M.switch_harness(name)
        local source = state.connection
        if not source then return handoff_warn "switch from an active root session" end
        local reason = handoff_blocked(source)
        if reason then return handoff_warn(reason) end
        if state.switching then return handoff_warn "a harness switch is already in progress" end
        if state.handoff then return handoff_warn "wait for the handoff to finish" end
        if state.harness == name then return true end
        local cmd = harness_command(name)
        if not cmd then return handoff_warn("unknown harness: " .. tostring(name)) end

        local function start_connection(handoff_data, new_path, new_block)
            local function fail(message)
                local candidate = state.switching
                state.switching = nil
                if candidate then
                    candidate.pending = {}
                    stop_job(candidate.job)
                end
                if new_block then
                    for i = #state.transcript.blocks, 1, -1 do
                        if state.transcript.blocks[i] == new_block then
                            table.remove(state.transcript.blocks, i)
                            break
                        end
                    end
                end
                if new_path then uv.fs_unlink(new_path) end
                state._on_change()
                M.schedule_render()
                return handoff_warn(message)
            end
            local candidate = launch_connection(cmd, name, true, fail, function(conn, init)
                local servers = state.mcp_servers or {}
                create_remote_session(conn, servers, function(err, result)
                    if state.switching ~= conn then return end
                    if err then return fail("session/new error: " .. H.json_text(err)) end
                    local reason_now = handoff_blocked(source)
                    if reason_now then return fail(reason_now) end

                    local saved, thread = pcall(
                        conversation.begin_segment,
                        state,
                        harness_name(),
                        name,
                        cmd,
                        result.sessionId,
                        handoff_data
                    )
                    if not saved then return fail("could not save the harness switch: " .. tostring(thread)) end
                    set_activity(nil)
                    adopt_session(source, conn, init, result, cmd, servers, thread)
                    for _, msg in ipairs(conn.startup_messages) do
                        handle_message(conn, msg)
                    end
                    conn.startup_messages = nil
                    record_history()
                    state._on_change()
                    M.schedule_render()
                    M.list_sessions()
                end)
            end)
            if candidate then
                vim.defer_fn(function()
                    if state.switching == candidate then fail("timed out starting " .. name) end
                end, 30000)
            end
            return candidate ~= nil
        end

        local existing = state.conversation and state.conversation.pendingHandoff
        if existing then
            return start_connection({
                text = existing.text,
                path = existing.path,
                from = existing.from,
                source_uri = existing.source_uri,
            }, nil, nil)
        end
        if not handoff.has_context(conversation.blocks(state), H.system_notification) then
            return start_connection(nil, nil, nil)
        end

        return request_handoff(
            source,
            { to = name, same_harness = false },
            function(result)
                start_connection(
                    { text = result.text, path = result.path, from = result.from },
                    result.path,
                    result.block
                )
            end
        )
    end

    local function begin_release_agent()
        local conn = state.connection
        local is_child = state.read_only or (conn and conn.owner_state ~= state)
        if is_child or not state.session_id or not transport_job() or not supports_session_close() then return nil end
        local id = state.session_id
        local settled = false
        request("session/close", { sessionId = id }, function() settled = true end)
        return function() return settled end
    end

    local function release_agent(wait_ms)
        local is_settled = begin_release_agent()
        if is_settled then vim.wait(wait_ms or 3000, is_settled, 50) end
    end

    M._begin_release = begin_release_agent

    local function cleanup_session()
        if closed then return end
        closed = true
        local buf = state.buf
        M.stop()
        close_preview()
        clear_all_images()
        if buf then pcall(vim.api.nvim_del_augroup_by_name, "acp_session_" .. buf) end
        state.buf = nil
        on_wipe(M)
    end

    ---@param opts? Coterie.StopOptions
    function M.stop(opts)
        opts = type(opts) == "table" and opts or {}
        local h = state.handoff
        if h then
            state.handoff = nil
            stop_handoff_timer(h.timer)
            h.timer = nil
            if h.block then
                for i = #state.transcript.blocks, 1, -1 do
                    if state.transcript.blocks[i] == h.block then
                        table.remove(state.transcript.blocks, i)
                        break
                    end
                end
            end
        end
        if not opts.skip_history and state.conversation and state.conn == "ready" then M.record_history() end
        local stopped_jobs = {}
        if state.switching then
            state.switching.pending = {}
            local sjob = state.switching.job
            stop_job(sjob)
            if sjob and sjob > 0 then stopped_jobs[#stopped_jobs + 1] = sjob end
            state.switching = nil
        end
        local conn = state.connection
        local is_child = state.read_only or (conn and conn.owner_state ~= state)
        local buf = state.buf
        local job = conn and conn.job
        elicitation().dismiss(state, "stop", { action = "decline" })
        state.prompt_queue = {}
        state.steer_inflight = nil
        if not is_child then
            if conn then conn.prompt = nil end
            machine().dispatch(state, "stop")
        end
        if not is_child and job and not opts.skip_release then release_agent(opts.wait_ms) end
        if is_child then
            if state.session_id then unregister_view(state.session_id) end
            if state.parent_controller and type(state.parent_controller._remove_child) == "function" then
                pcall(state.parent_controller._remove_child, state.session_id, M)
            end
        else
            if conn then conn.job = nil end
            stop_job(job, opts.wait_ms)
            if job and job > 0 then stopped_jobs[#stopped_jobs + 1] = job end
            if conn then
                conn.pending = {}
                for _, view in pairs(conn.views or {}) do
                    if view.state ~= state and view.on_connection_exit then pcall(view.on_connection_exit) end
                end
                conn.views = {}
            end
        end
        state.view = nil
        state.connection = nil
        machine().dispatch(state, "stop")
        set_activity(nil)
        if not closed and buf and vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf) then
            M.schedule_render()
        end
        return stopped_jobs
    end

    function M.close()
        local buf = state.buf
        if buf and vim.api.nvim_buf_is_valid(buf) then
            local wins = vim.fn.win_findbuf(buf)
            for _, win in ipairs(wins) do
                if vim.api.nvim_win_is_valid(win) then pcall(vim.api.nvim_win_close, win, true) end
            end
            if vim.api.nvim_buf_is_valid(buf) then pcall(vim.api.nvim_buf_delete, buf, { force = true }) end
        end
        cleanup_session()
    end

    function M.buffer() return state.buf end
    function M.child_uri() return state.child_uri end

    function M.fork_snapshot()
        local ok, snapshot = pcall(conversation.archive, conversation.blocks(state))
        if not ok then return nil, tostring(snapshot) end
        return {
            snapshot = snapshot,
            label = (state.conversation and state.conversation.label) or harness_name(),
        }
    end

    function M.history_entry()
        local thread = state.conversation
        if thread and state.session_id and state.conn == "ready" then
            local ok, snapshot = pcall(conversation.archive, state.transcript.blocks, thread.activeSnapshot)
            if ok then
                thread.activeSnapshot = snapshot
            else
                vim.notify("ACP: could not save the current transcript: " .. tostring(snapshot), vim.log.levels.WARN)
            end
        end
        return history_entry()
    end

    function M.record_history()
        local entry = M.history_entry()
        if entry then return history.record(entry) end
    end

    function M._remove_child(id, child)
        if id and state.children[id] == child then
            state.children[id] = nil
            state.updated_at = os.time()
        end
    end

    local function block_plain_text(block)
        if block.kind == "agent" or block.kind == "user" then
            return block.text or ""
        elseif block.kind == "tool" then
            return tool_summary(block, 120)
        elseif block.kind == "system" or block.kind == "plan" or block.kind == "indicator" then
            return block.text or ""
        elseif block.kind == "notice" then
            local text = block.title or "Notice"
            if block.description and block.description ~= "" then text = text .. " · " .. block.description end
            return text
        elseif block.kind == "question" then
            return table.concat(block.lines or {}, "\n")
        elseif block.kind == "compaction" then
            local text = "Compaction · " .. tostring(block.status or "updated")
            if block.error and block.error ~= "" then text = text .. " · " .. tostring(block.error) end
            if block.summary and block.summary ~= "" then text = text .. "\n" .. block.summary end
            return text
        elseif block.kind == "handoff" then
            local text = "Handoff"
            if block.from then text = text .. " from " .. tostring(block.from) end
            if block.to then text = text .. " to " .. tostring(block.to) end
            if block.path and block.path ~= "" then text = text .. " · " .. tostring(block.path) end
            if block.text and block.text ~= "" then text = text .. "\n" .. block.text end
            return text
        elseif block.kind == "session_message" then
            local header = "Session message"
            if block.sender then header = header .. " from " .. H.short_session_id(block.sender) end
            if block.recipient then header = header .. " to " .. H.short_session_id(block.recipient) end
            return header .. "\n" .. (block.text or "")
        end
        return block.text or ""
    end

    function M.last_agent_text()
        for i = #state.transcript.blocks, 1, -1 do
            local block = state.transcript.blocks[i]
            if block.kind == "agent" and (block.text or "") ~= "" then return block.text end
        end
    end

    function M.transcript_text(all)
        if not all then
            local reply = M.last_agent_text()
            if reply then return reply end
        end
        local parts = {}
        for _, block in ipairs(all and conversation.blocks(state) or state.transcript.blocks) do
            local notice = H.system_notification(block)
            if notice then
                parts[#parts + 1] = notice
            elseif block.kind == "user" and not block.local_prompt then
                local text = block.text or ""
                if text ~= "" then parts[#parts + 1] = "User: " .. text end
            elseif block.kind == "tool" then
                parts[#parts + 1] = block_plain_text(block)
            elseif block.kind == "agent" then
                local text = block.text or ""
                if text ~= "" then
                    if block.scope then
                        parts[#parts + 1] = ("[%s] %s"):format(H.short_session_id(block.scope), text)
                    else
                        parts[#parts + 1] = text
                    end
                end
            else
                local text = block_plain_text(block)
                if text ~= "" then parts[#parts + 1] = text end
            end
        end
        return table.concat(parts, "\n\n")
    end

    function M.last_reply() return M.transcript_text(false) end

    function M.config_choices() return config_choices() end

    local function first_user_prompt()
        for _, block in ipairs(state.transcript.blocks) do
            if block.kind == "user" and not H.system_notification(block) then
                local text = H.one_line(block.text or "", 60)
                if text ~= "" then return text end
            end
        end
        return nil
    end

    function M.agent_info()
        local background = vim.tbl_count(state.transcript.background_tasks)
        local working = state.switching ~= nil
            or state.handoff ~= nil
            or state.activity ~= nil
            or state.prompt_in_flight
            or state.status == "busy"
            or state.status == "loading"
            or state.status == "starting"
            or state.subagent_state == "running"
            or background > 0
        return {
            status = state.status,
            session_id = state.session_id,
            working = working,
            buf = state.buf,
            token = state.token,
            name = state.name,
            harness = state.harness,
            title = state.session_title,
            first_prompt = first_user_prompt(),
            read_only = state.read_only,
            draft = is_draft(),
            parent_token = state.parent_token,
            parent_address = state.parent_address,
            background = background,
            subagent_state = state.subagent_state,
            stop_reason = state.subagent_stop_reason,
            child_uri = state.child_uri,
            description = state.subagent_description,
            error = state.subagent_error,
            requires_action = state.status == "requires_action" or state.subagent_state == "requires_action",
            failed = state.status == "error" or state.status == "dead",
            exit_failed = state.exit_failed,
            replayed = state.replayed,
            questions = elicitation().summary(state),
        }
    end

    function M.info()
        local children = 0
        for _, child in pairs(state.children or {}) do
            local info = type(child) == "table" and type(child.agent_info) == "function" and child.agent_info() or nil
            if info and info.status ~= "dead" and info.status ~= "error" then children = children + 1 end
        end
        return vim.tbl_extend("force", M.agent_info(), {
            conn = state.conn,
            turn = state.turn,
            editor = state.editor,
            agent = state.agent_info,
            protocol_version = state.connection and state.connection.protocol_version,
            busy = state.switching ~= nil
                or state.handoff ~= nil
                or state.prompt_in_flight
                or state.status == "busy"
                or state.loading,
            cmd = state.cmd,
            session_title = state.session_title,
            cwd = state.cwd,
            root = state.root,
            parent_session_id = state.parent_session_id,
            model = model_value(),
            model_label = model_display(),
            effort = effort_value(),
            effort_label = effort_display(),
            show_diffs = state.show_diffs,
            verbosity = state.verbosity,
            depth = state.depth or 0,
            children = children,
            subagents = builtin_subagents(),
            usage = state.usage,
            phase = state.activity,
            queue = #(state.prompt_queue or {}),
            steering = steering.count(state.prompt_queue),
            turn_seq = state.turn_seq,
            updated_at = state.updated_at,
            started_at = state.started_at,
        })
    end

    function M.focus(focus)
        if closed then return false end
        local buf = state.buf
        if buf and vim.api.nvim_buf_is_valid(buf) then
            local wins = vim.fn.win_findbuf(buf)
            if wins[1] then
                state.host_win = wins[1]
                M.render()
                if focus ~= false then
                    vim.api.nvim_set_current_win(wins[1])
                    if not state.read_only then focus_prompt(false) end
                end
                return true
            end
        end
        return M.open_split { focus = focus ~= false } ~= nil
    end

    function M.focus_draft()
        if closed or state.read_only or state.inline_edit then return false end
        return M.focus(true)
    end

    function M.quote(lines, transcript_end)
        local buf = state.buf
        if closed or not buf or not vim.api.nvim_buf_is_loaded(buf) or state.read_only or state.rewind_pending then
            return
        end
        if state.inline_edit then
            return vim.notify("ACP: finish the current edit first (C-c or :Coterie cancel-edit)", vim.log.levels.WARN)
        end
        if transcript_end and transcript_end > draft_range(buf) then
            return vim.notify("ACP: select text above the draft", vim.log.levels.WARN)
        end
        for i, line in ipairs(lines) do
            lines[i] = line == "" and ">" or "> " .. line
        end
        vim.list_extend(lines, { "", "" })

        if vim.api.nvim_get_current_buf() ~= buf and not M.focus(true) then
            return vim.notify("Coterie: could not focus the target chat", vim.log.levels.WARN)
        end
        focus_prompt(false)
        local row = vim.fn.line "."
        local empty = vim.api.nvim_get_current_line() == ""
        if not empty then table.insert(lines, 1, "") end
        vim.api.nvim_buf_set_lines(buf, empty and row - 1 or row, row, true, lines)
        focus_prompt()
    end

    setup_buffer_events = function(buf)
        local group = vim.api.nvim_create_augroup("acp_session_" .. buf, { clear = true })
        local function shadow_lines()
            if not state.shadow_lines then state.shadow_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false) end
            return state.shadow_lines
        end
        local function update_shadow(first, last, new_last)
            local lines = vim.api.nvim_buf_get_lines(buf, first, new_last, false)
            buffer_view().splice(shadow_lines(), first, last, lines)
        end
        local function reject_change(message)
            if ui.pending_reject then return end
            local old_lines = {}
            for i, line in ipairs(shadow_lines()) do
                old_lines[i] = line
            end
            local old_draft = state.draft_bounds and { state.draft_bounds[1], state.draft_bounds[2] } or nil
            local token = {}
            local target_row = ui.normal_cursor_row
            local target_col = 0
            if vim.api.nvim_get_current_buf() == buf then target_col = vim.api.nvim_win_get_cursor(0)[2] end
            ui.pending_reject = token
            vim.schedule(function()
                if closed or ui.pending_reject ~= token then return end
                state.rendering = true
                local ok = pcall(set_lines, buf, 0, -1, old_lines)
                state.rendering = false
                ui.pending_reject = nil
                if ok and vim.api.nvim_buf_is_valid(buf) then
                    if old_draft then
                        mark_composer(buf, old_draft[1])
                        if state.card_mark then
                            local line_count = vim.api.nvim_buf_line_count(buf)
                            local card_row = math.max(0, math.min(line_count, old_draft[2]))
                            vim.api.nvim_buf_set_extmark(buf, NS_REGION, card_row, 0, {
                                id = state.card_mark,
                                right_gravity = false,
                            })
                        end
                    end
                    M.render()
                    if target_row and vim.api.nvim_get_current_buf() == buf then
                        local count = vim.api.nvim_buf_line_count(buf)
                        local row = math.max(1, math.min(count, target_row))
                        local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
                        vim.api.nvim_win_set_cursor(0, { row, math.min(target_col, #line) })
                        ui.normal_cursor_row = row
                    end
                    sync_editability(buf)
                    vim.notify(message or "ACP: transcript rows are read-only", vim.log.levels.WARN)
                end
            end)
        end
        local function old_draft_bounds()
            local b = state.draft_bounds
            if b then return b[1], b[2] end
            local ds, df = draft_range(buf)
            return ds, df
        end
        local function shift_draft_bounds(delta)
            if delta == 0 or not state.draft_bounds then return end
            local start = math.max(0, state.draft_bounds[1] + delta)
            local finish = math.max(start, state.draft_bounds[2] + delta)
            state.draft_bounds = { start, finish }
            mark_composer(buf, start)
        end
        local function target_for_row(row)
            if not row or state.rewind_pending then return end
            local ds, df = old_draft_bounds()
            if row > ds and row <= df and not state.read_only then return { kind = "draft", first = ds, last = df } end
            return buffer_view().editable_region(state, row)
        end
        local function change_within(range, first, last) return range and first >= range.first and last <= range.last end
        local function start_lazy_edit(range, delta)
            local target = range.target
            local count = range.last - range.first + delta
            local edit = {
                first = range.first,
                range = range,
                lines = vim.api.nvim_buf_get_lines(buf, range.first, range.first + count, false),
                nlines = count,
                attachments = clone_attachments(target.attachments),
                original = target.text or "",
                changed = true,
                undo_floor = ui.last_undo_seq or math.max(0, undo_sequence(buf) - 1),
            }
            if range.kind == "queue" then
                edit.queue_item = target
            else
                edit.block = target
            end
            shift_draft_bounds(delta)
            ui.insert_queue = nil
            state.inline_edit = edit
            ui.winbar_dirty = true
            machine().dispatch(state, "edit_start")
        end
        vim.api.nvim_create_autocmd("BufWriteCmd", {
            group = group,
            buffer = buf,
            callback = function()
                local saved_view = vim.fn.winsaveview()
                if state.inline_edit then
                    submit_inline_edit(saved_view)
                elseif question_at_cursor() then
                    submit_question(question_at_cursor(), saved_view)
                else
                    submit_prompt(saved_view, vim.v.cmdbang == 1)
                end
            end,
        })
        -- Terminal placements belong to the screen, even when another split has focus.
        local function hide_images()
            reset_inline_images()
            if ui.preview and ui.preview.img_id then close_preview() end
        end
        vim.api.nvim_create_autocmd("TabLeave", { group = group, callback = hide_images })
        vim.api.nvim_create_autocmd({ "BufWinLeave", "BufLeave" }, {
            group = group,
            buffer = buf,
            callback = function()
                if has_inline_images() then schedule_inline_refresh() end
            end,
        })
        vim.api.nvim_create_autocmd("TabEnter", {
            group = group,
            callback = function()
                if vim.fn.bufwinid(buf) ~= -1 then schedule_inline_refresh() end
            end,
        })
        vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
            group = group,
            callback = function(ev)
                if ev.event == "WinResized" then
                    local wins = type(vim.v.event) == "table" and vim.v.event.windows or nil
                    if type(wins) == "table" and #wins > 0 then
                        local hit = false
                        for _, w in ipairs(wins) do
                            if vim.api.nvim_win_is_valid(w) and vim.api.nvim_win_get_buf(w) == buf then
                                hit = true
                                break
                            end
                        end
                        if not hit then return end
                    end
                end
                if host_window() then
                    ui.fold_refresh_pending = true
                    M.schedule_render()
                    if has_inline_images() then
                        refresh_inline_images()
                        schedule_inline_refresh()
                    end
                end
            end,
        })
        vim.api.nvim_create_autocmd("WinClosed", {
            group = group,
            callback = function(ev)
                if state.host_win == tonumber(ev.match) then state.host_win = nil end
                if has_inline_images() then schedule_inline_refresh() end
            end,
        })
        vim.api.nvim_create_autocmd({ "BufDelete", "BufWipeout" }, {
            group = group,
            buffer = buf,
            callback = function()
                if not state.read_only or state.conn == "dead" then return cleanup_session() end
                -- The parent owns the transcript. Only release the window's view.
                clear_all_images()
                state.buf, ui.buf_ready, state.host_win = nil, nil, nil
                reset_editor()
                ui.render_dirty = true
                vim.api.nvim_del_augroup_by_id(group)
            end,
        })
        vim.api.nvim_create_autocmd("InsertEnter", {
            group = group,
            buffer = buf,
            callback = function()
                if not state.inline_edit then ui.insert_queue = queued_at_cursor() end
            end,
        })
        vim.api.nvim_create_autocmd({ "BufEnter", "BufWinEnter", "WinEnter", "InsertLeave" }, {
            group = group,
            buffer = buf,
            callback = function(ev)
                if ev.event == "InsertLeave" and ui.insert_queue then
                    ui.insert_queue = nil
                    if not state.inline_edit then flush_prompts() end
                end
                sync_editability(buf)
                sync_rule(buf)
                sync_winbar(buf)
                if ev.event == "BufWinEnter" then
                    if state._fold_sig then ui.fold_refresh_pending = true end
                    schedule_inline_refresh()
                    if vim.api.nvim_get_current_buf() == buf then
                        state.host_win = vim.api.nvim_get_current_win()
                        buffer_view().setup_window(state.host_win)
                    end
                end
                if ui.render_dirty or ui.fold_refresh_pending then M.schedule_render() end
            end,
        })
        vim.api.nvim_create_autocmd("CursorMovedI", {
            group = group,
            buffer = buf,
            callback = function()
                if draft_has_cursor(buf) or state.rewind_pending then return end
                if in_inline_edit(buf) then return end
                if buffer_view().editable_region(state, vim.api.nvim_win_get_cursor(0)[1]) then return end
                local edit_first, edit_last = inline_range()
                if state.inline_edit and edit_first and edit_last and edit_last > edit_first then
                    local cur = vim.api.nvim_win_get_cursor(0)
                    local row = math.max(edit_first + 1, math.min(edit_last, cur[1]))
                    local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
                    vim.api.nvim_win_set_cursor(0, { row, math.min(cur[2], #line) })
                    sync_editability(buf)
                    return
                end
                local start, finish = ensure_draft(buf)
                local row = math.max(start + 1, math.min(finish, vim.api.nvim_win_get_cursor(0)[1]))
                vim.api.nvim_win_set_cursor(0, { row, 0 })
            end,
        })
        vim.api.nvim_buf_attach(buf, false, {
            on_lines = function(_, changed_buf, _, first, last, new_last)
                if changed_buf ~= state.buf or state.rendering or (state.internal_write or 0) > 0 then return end
                if ui.pending_reject or ui.undoing_draft then return end
                local edit = state.inline_edit
                if ui.undoing_inline then
                    if not edit or not edit.first then return end
                    local rs = edit.first
                    local count = edit.nlines or #edit.lines
                    local re = rs + count
                    local delta = new_last - last
                    local inside = (first < re and last > rs) or (first == last and first >= rs and first <= re)
                    if inside then
                        ui.undo_inline_delta = (ui.undo_inline_delta or 0) + delta
                    elseif last <= rs then
                        edit.first = math.max(0, rs + delta)
                        if state.draft_bounds then
                            local ds = math.max(0, state.draft_bounds[1] + delta)
                            local df = math.max(ds, state.draft_bounds[2] + delta)
                            state.draft_bounds = { ds, df }
                            mark_composer(buf, ds)
                        end
                    end
                    return
                end
                if not edit then
                    local row = ui.normal_cursor_row
                    if not row and vim.api.nvim_get_current_buf() == buf then
                        row = vim.api.nvim_win_get_cursor(0)[1]
                    end
                    local info = target_for_row(row)
                    if not change_within(info, first, last) then
                        info = nil
                        for _, candidate in ipairs { first + 1, first, last } do
                            local alt = target_for_row(candidate)
                            if change_within(alt, first, last) then
                                info = alt
                                break
                            end
                        end
                    end
                    if not info then
                        local queue_item = row and regions.target(state, row, "queue")
                        if queue_item and queue_item.steer_state ~= nil then
                            reject_change "ACP: message is being steered; wait for it to settle before editing"
                        else
                            reject_change()
                        end
                        return
                    end
                    local delta = new_last - last
                    if info.kind == "draft" then
                        update_shadow(first, last, new_last)
                        if state.draft_bounds then
                            state.draft_bounds[2] = math.max(state.draft_bounds[1], state.draft_bounds[2] + delta)
                        end
                        return
                    end
                    start_lazy_edit(info, delta)
                    update_shadow(first, last, new_last)
                    return
                end
                if not edit.first then return end
                local rs = edit.first
                local count = edit.nlines or #edit.lines
                local re = rs + count
                local delta = new_last - last
                local row = ui.normal_cursor_row
                if not row and vim.api.nvim_get_current_buf() == buf then row = vim.api.nvim_win_get_cursor(0)[1] end
                local ds, df = old_draft_bounds()
                local in_draft, in_inline
                if row and row > ds and row <= df then
                    in_draft = first >= ds and last <= df
                elseif row and row > rs and row <= re then
                    in_inline = first >= rs and last <= re
                else
                    if first >= rs and last <= re then
                        in_inline = true
                    elseif first >= ds and last <= df then
                        in_draft = true
                    end
                end
                if not in_draft and not in_inline then
                    reject_change()
                    return
                end
                if in_draft then
                    update_shadow(first, last, new_last)
                    if state.draft_bounds then
                        state.draft_bounds[2] = math.max(state.draft_bounds[1], state.draft_bounds[2] + delta)
                    end
                    return
                end
                edit.changed = true
                edit.nlines = count + delta
                if re <= ds then shift_draft_bounds(delta) end
                update_shadow(first, last, new_last)
            end,
        })
        vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "TextChangedP" }, {
            group = group,
            buffer = buf,
            callback = function()
                if ui.pending_reject or ui.undoing_inline then return end
                ensure_draft(buf)
                local edit = state.inline_edit
                if edit and edit.first and not state.rendering then
                    if (edit.nlines or 0) < 1 then
                        pcall(vim.cmd.undojoin)
                        state.rendering = true
                        local ok = pcall(set_lines, buf, edit.first, edit.first, { "" })
                        state.rendering = false
                        if not ok then return end
                        edit.nlines = 1
                        edit.lines = { "" }
                        if state.draft_bounds and edit.first <= state.draft_bounds[1] then shift_draft_bounds(1) end
                        if vim.api.nvim_get_current_buf() == buf then
                            local row = edit.first + 1
                            local cur = vim.api.nvim_win_get_cursor(0)
                            if cur[1] < row or cur[1] > row then vim.api.nvim_win_set_cursor(0, { row, 0 }) end
                        end
                    else
                        local first, last = inline_range()
                        if first and last then edit.lines = vim.api.nvim_buf_get_lines(buf, first, last, false) end
                    end
                    if edit.changed and edit_restored(edit) then return cancel_inline_edit() end
                    if edit.range then regions.resize(state, edit.range, edit.first + edit.nlines) end
                end
                sync_rule(buf)
                if ui.winbar_dirty then
                    ui.winbar_dirty = nil
                    sync_winbar(buf)
                end
                sync_editability(buf)
                update_input_decorations()
                if has_inline_images() then
                    sync_image_rows(buf)
                    refresh_inline_images()
                end
                ui.last_undo_seq = undo_sequence(buf)
            end,
        })
        vim.api.nvim_create_autocmd("CursorMoved", {
            group = group,
            buffer = buf,
            callback = function()
                ui.normal_cursor_row = vim.api.nvim_win_get_cursor(0)[1]
                sync_editability(buf)
                local preview = ui.preview
                if preview then
                    local keep = false
                    if preview.win and vim.api.nvim_win_is_valid(preview.win) then
                        local cur
                        if preview.block then
                            keep = preview_at_cursor() == preview.block
                            if keep and preview.anchor then
                                cur = vim.api.nvim_win_get_cursor(0)
                                if cur[1] == preview.anchor[1] and cur[2] ~= preview.anchor[2] then
                                    keep = false
                                else
                                    preview.anchor = { cur[1], cur[2] }
                                    preview.anchor_line = vim.api.nvim_buf_get_lines(buf, cur[1] - 1, cur[1], false)[1]
                                    local sp = vim.fn.screenpos(0, cur[1], cur[2] + 1)
                                    preview.anchor_screen_row = sp and sp.row or nil
                                end
                            end
                        elseif preview.anchor then
                            cur = vim.api.nvim_win_get_cursor(0)
                            keep = cur[1] == preview.anchor[1] and cur[2] == preview.anchor[2]
                        end
                    end
                    if not keep then close_preview() end
                end
                if has_inline_images() then
                    refresh_inline_images()
                    if ui.preview then schedule_inline_refresh_after_redraw() end
                end
            end,
        })
        vim.api.nvim_create_autocmd("WinScrolled", {
            group = group,
            callback = function()
                if not has_inline_images() then return end
                local ev = type(vim.v.event) == "table" and vim.v.event or nil
                if ev then
                    local hit = false
                    for key in pairs(ev) do
                        local win = tonumber(key)
                        if win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
                            hit = true
                            break
                        end
                    end
                    if not hit then return end
                end
                refresh_inline_images()
                if ui.preview then schedule_inline_refresh_after_redraw() end
            end,
        })
        vim.api.nvim_create_autocmd("BufWipeout", {
            group = group,
            callback = function(ev)
                if ui.preview and ev.buf == ui.preview.buf then close_preview() end
            end,
        })
    end

    local function complete_config_option(opt, arglead)
        if not opt then return {} end
        local out = {}
        local lead = (arglead or ""):lower()
        for _, item in ipairs(H.option_choices(opt)) do
            local value = tostring(item.value)
            if value:lower():sub(1, #lead) == lead then out[#out + 1] = value end
        end
        return out
    end

    function M.complete_model(arglead)
        local choices = is_draft() and (registry().harness_choices(state.harness).model or {})
            or H.option_choices(model_option())
        local query = vim.trim(arglead or "")
        if query ~= "" then
            local entries = vim.tbl_map(function(choice)
                local id = tostring(choice.value)
                local name = tostring(choice.name or id)
                return { choice = choice, text = name == id and id or (name .. " " .. id) }
            end, choices)
            choices = vim.tbl_map(
                function(entry) return entry.choice end,
                vim.fn.matchfuzzy(entries, query, { key = "text" })
            )
        end
        return vim.tbl_map(function(item) return tostring(item.value) end, choices)
    end

    function M.complete_reasoning(arglead)
        if is_draft() then
            local choices = registry().harness_choices(state.harness, pending_model).effort
                or registry().harness_choices(state.harness).effort
                or {}
            local out, lead = {}, (arglead or ""):lower()
            for _, item in ipairs(choices) do
                local value = tostring(item.value)
                if value:lower():sub(1, #lead) == lead then out[#out + 1] = value end
            end
            return out
        end
        return complete_config_option(reasoning_option(), arglead)
    end

    return M
end

return { new_session = new_session }
