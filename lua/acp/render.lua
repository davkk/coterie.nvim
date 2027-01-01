local agents = require "acp.agents"
local images = require "acp.images"
local M = {}

function M.comment_safe(text) return (text:gsub("(%-%-!?)>", "%1&gt;")) end

local function is_quote_line(line)
    return line:match "^%s*>" ~= nil or line:match "^%s*[%-%+%*]%s+>" ~= nil or line:match "^%s*%d+[.)]%s+>" ~= nil
end

-- Attachment cards are not message text. Without a blank line, markdown
-- parsers treat the card lines as lazy continuation of a trailing blockquote
-- paragraph and paint the border with the quote highlight.
function M.needs_attachment_gap(text)
    if type(text) ~= "string" or text == "" then return false end
    local lines = vim.split(text, "\n", { plain = true })
    local last = #lines
    while last > 0 and lines[last]:match "^%s*$" do
        last = last - 1
    end
    if last == 0 or last < #lines then return false end
    for i = last, 1, -1 do
        if lines[i]:match "^%s*$" then break end
        if is_quote_line(lines[i]) then return true end
    end
    return false
end

local function session_message_header(state, block)
    local peer, direction = agents.linked_session(state, block)
    if peer then
        local name = agents.display_name(peer.name or peer.session_title or peer.subagent_description or "agent")
        local buffer = agents.buffer_name(peer)
        return ("[Session message %s %s · %s]"):format(direction, name, buffer)
    end
    local header = "[Session message"
    local function endpoint(preposition, id)
        if type(id) ~= "string" or id == state.session_id then return end
        local label = #id > 12 and ("..." .. id:sub(-12)) or id
        header = header .. " " .. preposition .. " " .. label
    end
    endpoint("from", block.sender)
    endpoint("to", block.recipient)
    return header .. "]"
end

local function subagent_header(block)
    local name = agents.display_name(block.name or "Subagent")
    local detail = block.error or block.result or block.task or block.description
    if detail then
        detail = vim.trim((detail:gsub("%s+", " ")))
        if vim.fn.strchars(detail) > 90 then detail = vim.fn.strcharpart(detail, 0, 87) .. "..." end
        if detail ~= "" and detail ~= name then name = name .. " - " .. detail end
    end
    return table.concat { "[", block.status, " · ", name, " · ", block.uri, "]" }
end

function M.message_preview(block, system_notification)
    local title, body = "System message", block.text or ""
    local fields = {}
    local function field(label, value)
        if value and value ~= vim.NIL and value ~= "" then fields[#fields + 1] = label .. ": " .. tostring(value) end
    end
    if block.scope then field("Session", block.scope:gsub("^session:", "")) end
    if block.worker_link then
        title = "Worker link"
        local link = block.worker_link
        local function clean(value)
            if type(value) ~= "string" then return nil end
            value = vim.trim((value:gsub("[%[%]\r\n]+", " ")))
            if value == "" then return nil end
            return value
        end
        field("Name", clean(link.name))
        field("Harness", clean(link.harness))
        field("Model", clean(link.model))
        field("Effort", clean(link.effort))
        field("URI", link.uri or block.text)
        body = ""
    elseif block.kind == "user" then
        title = "System notification"
        body = system_notification(block, true) or ""
    elseif block.kind == "subagent" then
        title = "Subagent"
        field("Name", block.name)
        field("Status", block.status)
        field("Description", block.description)
        field("Session", block.session_id)
        field("Error", block.error)
        for _, message in ipairs(block.messages) do
            fields[#fields + 1] = ""
            field(message.direction == "to" and "Assignment" or "Reply", message.text)
        end
        if block.result ~= block.reply then body = block.result or "" end
    elseif block.kind == "session_message" then
        title = "Session message"
        field("From", block.sender)
        field("To", block.recipient)
        field("Message ID", block.message_id)
    elseif block.kind == "agent" then
        title = "Session message"
    elseif block.kind == "question_result" then
        title = "Question"
    elseif block.kind == "notice" then
        title = "Notice"
        if block.severity ~= "info" then field("Severity", block.severity) end
        local update = block.update
        local task = block.task
        if task then
            title = "System notification"
            field("Task", task.name)
            field("Status", task.state)
            field("Task ID", task.id)
            field("Tool call", task.tool_call_id)
            if task.description ~= task.name then field("Description", task.description) end
            body = task.summary or ""
        elseif update and update.sessionUpdate ~= "notice" then
            title = "Session update"
            body = vim.inspect(update)
        else
            field("Title", update and update.title or block.title)
            body = block.details or (update and update.description) or block.description or ""
        end
    elseif block.kind == "compaction" then
        title = "Compaction"
        field("Compaction ID", block.compaction_id)
        field("Status", block.status)
        field("Error", block.error)
        body = block.summary or ""
        if block.status ~= "in_progress" and not body:find "%S" then
            body = "The agent did not provide a compaction summary."
        end
    elseif block.kind == "handoff" then
        title = "Handoff"
        field("From", block.from)
        field("To", block.to)
        field("Source", block.source_uri)
        field("Target", block.target_uri)
        field("Status", block.status)
        field("File", block.path)
        body = block.text or ""
        if block.status == "in_progress" then
            body = "Writing handoff"
        elseif not body:find "%S" then
            body = "The agent did not provide a handoff document."
        end
    elseif block.kind == "indicator" and block.switch then
        title = "Switch"
        body = block.text or ""
    end
    if body ~= "" and body ~= vim.NIL then
        if #fields > 0 then fields[#fields + 1] = "" end
        fields[#fields + 1] = tostring(body)
    end
    return title, vim.split(table.concat(fields, "\n"), "\n", { plain = true })
end

local function is_skill_tool(block)
    if block.skill then return true end
    local name = block.name and tostring(block.name):lower() or ""
    local kind = block.tool_kind and tostring(block.tool_kind):lower() or ""
    local title = block.title and tostring(block.title):lower() or ""
    return name == "skill" or kind == "skill" or title:match "^skill[%s:·%-]" ~= nil
end

local strwidth = vim.api.nvim_strwidth
local agent_text_cache = setmetatable({}, { __mode = "k" })

local function display_width(s, col)
    if s:find("\t", 1, true) then return vim.fn.strdisplaywidth(s, col or 0) end
    return strwidth(s)
end

local BACKSLASH = string.byte "\\"
local BACKTICK = string.byte "`"
local PIPE = string.byte "|"
local COLON = string.byte ":"
local OPEN_BRACKET = string.byte "["
local SLASH = string.byte "/"
local ASTERISK = string.byte "*"
local UNDERSCORE = string.byte "_"
local TILDE = string.byte "~"
local SPACE = string.byte " "
local TAB = string.byte "\t"
local CR = string.byte "\r"

local function skip_code_span(s, start)
    local n = #s
    local p = start + 1
    while p <= n and s:byte(p) == BACKTICK do
        p = p + 1
    end
    local run_len = p - start
    while p <= n do
        if s:byte(p) == BACKTICK then
            local q = p
            while q <= n and s:byte(q) == BACKTICK do
                q = q + 1
            end
            if q - p == run_len then return q end
            p = q
        else
            p = p + 1
        end
    end
    return start + run_len
end

local function split_table_row(line)
    if not line:find("|", 1, true) then return nil end
    local s = vim.trim(line)
    local n = #s
    local cells = {}
    local first, i = 1, 1
    while i <= n do
        local b = s:byte(i)
        if b == BACKSLASH then
            i = i + 2
        elseif b == BACKTICK then
            i = skip_code_span(s, i)
        elseif b == PIPE then
            cells[#cells + 1] = vim.trim(s:sub(first, i - 1))
            i = i + 1
            first = i
        else
            i = i + 1
        end
    end
    if #cells == 0 then return nil end
    local trailing_pipe = first > n
    if not trailing_pipe then cells[#cells + 1] = vim.trim(s:sub(first)) end
    local leading_pipe = s:byte(1) == PIPE
    if leading_pipe then table.remove(cells, 1) end
    if #cells == 0 then return nil end
    return {
        cells = cells,
        indent = line:match "^%s*",
        leading_pipe = leading_pipe,
        trailing_pipe = trailing_pipe,
    }
end

local function is_table_separator(row, expected)
    if not row or #row.cells ~= expected then return false end
    for _, cell in ipairs(row.cells) do
        if not cell:match "^:?%-+:?$" then return false end
    end
    return true
end

local function align_table(rows, limit, widths)
    local separator = rows[2].cells
    local indent, indent_width = rows[1].indent, display_width(rows[1].indent)
    local has_leading_pipe, has_trailing_pipe, columns = false, false, 0
    for _, row in ipairs(rows) do
        local width = display_width(row.indent)
        if width < indent_width then
            indent, indent_width = row.indent, width
        end
        has_leading_pipe = has_leading_pipe or row.leading_pipe
        has_trailing_pipe = has_trailing_pipe or row.trailing_pipe
        columns = math.max(columns, #row.cells)
    end
    local out = {}
    for i, row in ipairs(rows) do
        out[i] = indent .. (row.leading_pipe and "| " or has_leading_pipe and "  " or "")
    end
    local divider = widths and {}
    local prefix = out[2]
    local start = indent_width + (has_leading_pipe and 2 or 0)
    local budget = limit and limit - start - 3 * (columns - 1) - (has_trailing_pipe and 2 or 0)
    local remaining = budget
    for col = 1, columns do
        local width, sizes = 0, {}
        for i, row in ipairs(rows) do
            local cell = row.cells[col]
            if cell then
                sizes[i] = display_width(cell, start)
                width = math.max(width, sizes[i])
            end
        end
        if remaining then
            remaining = remaining - width
            if remaining < 0 then return nil, budget, columns end
        end
        if divider then
            width = math.min(width, widths[col])
            divider[col] = string.rep("-", width)
        end
        local marker = separator[col] or ""
        for i, row in ipairs(rows) do
            local cell = row.cells[col]
            if cell then
                local pad, left = math.max(0, width - sizes[i]), 0
                if marker:byte(-1) == COLON then
                    left = marker:byte(1) == COLON and math.floor(pad / 2) or pad
                    if left > 0 and cell:find("\t", 1, true) then
                        local size = vim.fn.strdisplaywidth(cell, start + left)
                        if left + size <= width then
                            pad = width - size
                        else
                            left = 0
                        end
                    end
                end
                out[i] = out[i] .. string.rep(" ", left) .. cell
                if col < #row.cells or row.trailing_pipe then
                    out[i] = out[i] .. string.rep(" ", pad - left) .. " |"
                    if col < #row.cells then out[i] = out[i] .. " " end
                end
            end
        end
        start = start + width + 3
    end
    if not divider then return out end
    local rule = prefix .. table.concat(divider, " | ") .. (rows[2].trailing_pipe and " |" or "")
    local lines = { out[1], out[2] }
    for i = 3, #rows do
        if i > 3 and not rows[i].continuation then lines[#lines + 1] = rule end
        lines[#lines + 1] = out[i]
    end
    return lines
end

local function cell_words(cell)
    local words, first, i, n = {}, 1, 1, #cell
    local protected = false
    local function add_word(last)
        local word = { first, last }
        if protected then word.protected = true end
        words[#words + 1] = word
        protected = false
    end
    while i <= n do
        local b = cell:byte(i)
        if b == BACKSLASH then
            protected = true
            i = i + 2
        elseif b == BACKTICK then
            protected = true
            i = skip_code_span(cell, i)
        elseif b == OPEN_BRACKET then
            local after = cell:match("^%b[]%b()()", i) or cell:match("^%b[]()", i)
            if after then protected = true end
            i = after or i + 1
        elseif b == SLASH and (cell:byte(i + 1) == BACKTICK or cell:byte(i + 1) == OPEN_BRACKET) then
            add_word(i)
            i = i + 1
            first = i
        elseif i == first and (b == ASTERISK or b == UNDERSCORE or b == TILDE) then
            local marker = cell:match("^[*_~]+", i)
            local _, last = cell:find(marker, i + #marker, true)
            if last then protected = true end
            i = (last or i) + 1
        elseif b == SPACE or (b >= TAB and b <= CR) then
            add_word(i - 1)
            i = cell:match("^%s+()", i)
            first = i
        else
            i = i + 1
        end
    end
    add_word(n)
    return words
end

local function split_long_words(cell, words, width)
    local parts = {}
    for _, word in ipairs(words) do
        if word[3] <= width or word.protected then
            parts[#parts + 1] = word
        else
            local first, pos, size = word[1], word[1], 0
            for _, ch in ipairs(vim.fn.split(cell:sub(first, word[2]), "\\zs")) do
                local w = strwidth(ch)
                if size > 0 and size + w > width then
                    parts[#parts + 1] = { first, pos - 1, size }
                    first, size = pos, 0
                end
                pos, size = pos + #ch, size + w
            end
            parts[#parts + 1] = { first, word[2], size }
        end
    end
    return parts
end

local function wrap_cell(cell, words, width, cell_width)
    if (cell_width or display_width(cell)) <= width then return { cell } end
    local lines, first, last = {}, 1, 0
    if cell:find("\t", 1, true) then
        for _, word in ipairs(words) do
            if last > 0 and vim.fn.strdisplaywidth(cell:sub(first, word[2])) > width then
                lines[#lines + 1] = cell:sub(first, last)
                first = word[1]
            end
            last = word[2]
        end
    else
        local line_w = 0
        for _, word in ipairs(words) do
            local w = word[3]
            if last == 0 then
                line_w = w
            else
                local gap_w = (word[1] == last + 2 and cell:byte(last + 1) == SPACE) and 1
                    or strwidth(cell:sub(last + 1, word[1] - 1))
                if line_w + gap_w + w > width then
                    lines[#lines + 1] = cell:sub(first, last)
                    first = word[1]
                    line_w = w
                else
                    line_w = line_w + gap_w + w
                end
            end
            last = word[2]
        end
    end
    lines[#lines + 1] = cell:sub(first)
    return lines
end

local function grow_columns(widths, targets, budget)
    if budget <= 0 then return budget end
    local extra = 0
    for col, width in ipairs(widths) do
        extra = extra + math.max(0, targets[col] - width)
    end
    for col, width in ipairs(widths) do
        local need = targets[col] - width
        if need > 0 then
            local share = math.min(need, math.floor(budget * need / extra))
            widths[col] = width + share
            budget, extra = budget - share, extra - need
        end
    end
    return budget
end

local function format_markdown_table(rows, limit)
    local lines, budget, columns = align_table(rows, limit)
    if lines then return lines end

    local widths, spans, longest, natural = {}, {}, {}, {}
    for col = 1, columns do
        local header = display_width(rows[1].cells[col] or "")
        local marker = rows[2].cells[col] or "-"
        widths[col] = math.max(header, #marker)
        budget = budget - widths[col]
        spans[col], longest[col], natural[col] = 0, 0, widths[col]
    end
    if budget < 0 then return nil end

    for i = 3, #rows do
        local row = rows[i]
        row.words = {}
        row.cell_widths = {}
        for col, cell in ipairs(row.cells) do
            local size = display_width(cell)
            row.cell_widths[col] = size
            natural[col] = math.max(natural[col], size)
            row.words[col] = cell_words(cell)
            for _, word in ipairs(row.words[col]) do
                local width = display_width(cell:sub(word[1], word[2]))
                word[3] = width
                if not word.protected or width <= widths[col] + budget then
                    if word.protected then spans[col] = math.max(spans[col], width) end
                    longest[col] = math.max(longest[col], width)
                end
            end
        end
    end
    budget = grow_columns(widths, spans, budget)
    budget = grow_columns(widths, longest, budget)
    grow_columns(widths, natural, budget)

    local wrapped = { rows[1], rows[2] }
    for i = 3, #rows do
        local row, height = rows[i], 1
        local cells = {}
        for col, cell in ipairs(row.cells) do
            local words = row.words[col]
            if row.cell_widths[col] > widths[col] and longest[col] > widths[col] then
                words = split_long_words(cell, words, widths[col])
            end
            cells[col] = wrap_cell(cell, words, widths[col], row.cell_widths[col])
            height = math.max(height, #cells[col])
        end
        for line = 1, height do
            local part = {
                continuation = line > 1,
                indent = row.indent,
                leading_pipe = row.leading_pipe,
                trailing_pipe = row.trailing_pipe,
                cells = {},
            }
            for col, cell in ipairs(cells) do
                part.cells[col] = cell[line] or ""
            end
            wrapped[#wrapped + 1] = part
        end
    end
    return align_table(wrapped, nil, widths)
end

---@param line string
---@return string? marker
---@return integer? length
---@return string? rest
local function fence_token(line)
    local indent, marker, rest = line:match "^(%s*)(```+)(.*)$"
    if not marker then
        indent, marker, rest = line:match "^(%s*)(~~~+)(.*)$"
    end
    if not marker or #indent > 3 then return nil end
    if marker:sub(1, 1) == "`" and rest:find("`", 1, true) then return nil end
    return marker:sub(1, 1), #marker, rest
end

local function missing_fence(text)
    if type(text) ~= "string" or text == "" then return end
    if not text:find("```", 1, true) and not text:find("~~~", 1, true) then return end
    local fence_char, fence_len = nil, 0
    for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
        local ch, len, rest = fence_token(line)
        if ch and len and rest then
            if not fence_char then
                fence_char, fence_len = ch, len
            elseif ch == fence_char and len >= fence_len and rest:match "^%s*$" then
                fence_char, fence_len = nil, 0
            end
        end
    end
    if fence_char then return string.rep(fence_char, fence_len) end
end

local function balance_markdown_fences(text)
    local closer = missing_fence(text)
    if not closer then return text end
    return text .. (text:sub(-1) == "\n" and "" or "\n") .. closer
end

local function render_markdown_tables(text, width)
    if type(text) ~= "string" or not text:find("|", 1, true) or not text:find("-", 1, true) then return text end
    local lines = vim.split(text, "\n", { plain = true })
    local out, fence_char, fence_len = {}, nil, 0
    local i, n = 1, #lines
    while i <= n do
        local line = lines[i]
        local ch, len, rest = fence_token(line)
        if ch and len and rest then
            if not fence_char then
                fence_char, fence_len = ch, len
            elseif ch == fence_char and len >= fence_len and rest:match "^%s*$" then
                fence_char, fence_len = nil, 0
            end
            out[#out + 1] = line
            i = i + 1
        else
            local next_line = not fence_char and i < n and lines[i + 1] or nil
            local maybe_table = next_line
                and next_line:find("-", 1, true)
                and next_line:find("|", 1, true)
                and line:find("|", 1, true)
            local headers = maybe_table and split_table_row(line) or nil
            local separator = headers and split_table_row(next_line) or nil
            if headers and is_table_separator(separator, #headers.cells) then
                local rows = { headers, separator }
                local j = i + 2
                while j <= n do
                    local row = split_table_row(lines[j])
                    if not row then break end
                    rows[#rows + 1] = row
                    j = j + 1
                end
                vim.list_extend(out, format_markdown_table(rows, width) or vim.list_slice(lines, i, j - 1))
                i = j
            else
                out[#out + 1] = line
                i = i + 1
            end
        end
    end
    return table.concat(out, "\n")
end

function M.agent_text(segment, width)
    local text = segment.text
    local cached = agent_text_cache[segment]
    if cached and cached.text == text and cached.width == width then return cached.rendered end
    local rendered = render_markdown_tables(balance_markdown_fences(text), width):gsub("\n+$", "")
    agent_text_cache[segment] = { text = text, width = width, rendered = rendered }
    return rendered
end

function M.render_lines(env)
    local state = env.state
    local width, height = env.viewport_size()
    local preview_cells = env.preview_cells
    local layout_card_group = env.layout_card_group
    local resolve_markdown_image = env.resolve_markdown_image
    local tool_images_for = env.tool_images
    local tool_run_summary = env.tool_run_summary
    local one_line = env.one_line
    local tool_line = env.tool_line
    local tool_diff_block = env.tool_diff_block
    local short_session_id = env.short_session_id
    local system_notification = env.system_notification
    local parts = {}
    local function is_indicator(part) return part and part.message and part.message.kind == "indicator" end
    local function is_status_key(key) return key == "compaction" or key == "handoff" end

    local function add_part(key, text, cards, gap)
        local previous = parts[#parts]
        parts[#parts + 1] = {
            key = key,
            text = text,
            cards = cards,
            gap = is_status_key(key) or (gap ~= false and not is_indicator(previous)),
        }
    end
    local function add_message(block, text, gap)
        add_part("message", text, nil, gap)
        parts[#parts].message = block
    end
    local max_total_w = math.max(1, width - 2)
    local attachment_w = math.max(1, math.min(5, width))
    local attachment_h = math.max(1, math.min(2, height))
    local inline_w = math.max(1, math.floor(width / 2))
    local inline_h = math.max(1, math.floor(height / 2))
    local function attachment_parts(attachments)
        local cards, fallback = {}, {}
        for _, att in ipairs(attachments or {}) do
            local cw, ch = preview_cells(att, attachment_w, attachment_h)
            if cw and ch then
                cards[#cards + 1] = { att = att, cw = cw, ch = ch }
            else
                fallback[#fallback + 1] = "[Image]"
            end
        end
        local card_text, entries = nil, nil
        if #cards > 0 then
            card_text, entries = layout_card_group(cards, max_total_w, 0)
        end
        return #fallback > 0 and table.concat(fallback, "\n") or nil, card_text, entries
    end

    local tool_diffs = {}
    local function tool_diff(block)
        if not tool_diff_block then return nil end
        local cached = tool_diffs[block]
        if cached ~= nil then return cached or nil end
        local text = tool_diff_block(block)
        tool_diffs[block] = text or false
        return text
    end
    local tool_imgs = {}
    local function tool_images(block)
        if not tool_images_for then return nil end
        local cached = tool_imgs[block]
        if cached ~= nil then return cached or nil end
        local imgs = tool_images_for(block)
        tool_imgs[block] = imgs or false
        return imgs
    end
    local function add_agent_text(seg, rendered)
        if not resolve_markdown_image or not images.has_markdown_image(rendered) then
            add_part(seg, rendered)
            return
        end
        local lines = vim.split(rendered, "\n", { plain = true })
        local fence_char, fence_len = nil, 0
        local chunk = {}
        local emitted = false
        local seg_id = tostring(seg)
        local function flush_chunk()
            if #chunk == 0 then return end
            add_part(emitted and "agent_text" or seg, table.concat(chunk, "\n"), nil, not emitted)
            chunk = {}
            emitted = true
        end
        for line_idx, line in ipairs(lines) do
            local ch, len, rest = fence_token(line)
            if fence_char then
                if ch == fence_char and len and len >= fence_len and rest and not rest:find "%S" then
                    fence_char, fence_len = nil, 0
                end
                chunk[#chunk + 1] = line
            elseif ch and len then
                fence_char, fence_len = ch, len
                chunk[#chunk + 1] = line
            else
                chunk[#chunk + 1] = line
                local targets = images.extract_line_images(line)
                if #targets > 0 then
                    local cards = {}
                    for img_idx, target in ipairs(targets) do
                        local slot = seg_id .. ":" .. tostring(line_idx) .. ":" .. tostring(img_idx)
                        local att = resolve_markdown_image(target, slot)
                        if att then
                            local cw, ch_cells = preview_cells(att, inline_w, inline_h)
                            if cw and ch_cells then cards[#cards + 1] = { att = att, cw = cw, ch = ch_cells } end
                        end
                    end
                    if #cards > 0 then
                        local attachment_gap = M.needs_attachment_gap(table.concat(chunk, "\n"))
                        flush_chunk()
                        local card_text, entries = layout_card_group(cards, max_total_w, 0)
                        add_part(
                            { kind = "markdown_image", seg = seg, line = line_idx },
                            card_text,
                            entries,
                            attachment_gap
                        )
                        emitted = true
                    end
                end
            end
        end
        if not emitted then
            add_part(seg, rendered)
        elseif #chunk > 0 then
            flush_chunk()
        end
    end
    local active_blocks = agents.group_children(state, require("acp.conversation").blocks(state))
    if state.read_only and state.replayed and #active_blocks == 0 then
        add_part("system", "[No messages were replayed for this subagent.]")
        local task = state.subagent_description
        if task and task:find "%S" then add_part("assignment", balance_markdown_fences(task)) end
    end
    local tool_count_at = {}
    local folded_tools = {}
    local tool_run = {}
    local summary_only = env.verbosity == "low"
    local visible_count = summary_only and 0 or 2
    local function flush_tool_run()
        if #tool_run == 0 then return end
        local hidden = #tool_run - visible_count
        if hidden > 0 then
            local folded = visible_count > 0 and vim.list_slice(tool_run, 1, hidden) or tool_run
            for _, folded_block in ipairs(folded) do
                folded_tools[folded_block] = true
            end
            tool_count_at[tool_run[1]] = {
                text = tool_run_summary(folded),
                hidden = hidden,
            }
        end
        tool_run = {}
    end
    if env.verbosity ~= "high" then
        for _, block in ipairs(active_blocks) do
            if
                block.kind == "tool"
                and (
                    summary_only
                    or (
                        block.status == "completed"
                        and not block.backgrounded
                        and not agents.linked_session(state, block)
                        and not tool_images(block)
                        and not tool_diff(block)
                        and not (block.subagent or is_skill_tool(block))
                    )
                )
            then
                tool_run[#tool_run + 1] = block
            else
                flush_tool_run()
            end
        end
        flush_tool_run()
    end

    local prev_tool = false
    local prev_skill = false
    local prev_subagent = false
    for _, block in ipairs(active_blocks) do
        local notice = system_notification(block)
        if block.kind ~= "tool" then
            prev_skill, prev_subagent = false, false
        end
        if notice then
            add_message(block, "[" .. notice .. "]")
            prev_tool = false
            prev_subagent = false
        elseif block.kind == "user" then
            local editing = state.inline_edit and state.inline_edit.block == block
            local text = editing and table.concat(state.inline_edit.lines, "\n") or (block.text or "")
            local attachments = editing and state.inline_edit.attachments or block.attachments
            local fallback_text, card_text, entries = attachment_parts(attachments)
            if editing and entries then
                for _, entry in ipairs(entries) do
                    entry.edit_block = block
                end
            end
            -- Keep the editable span byte-for-byte identical to the ACP prompt.
            add_part(block, text)
            local closer = missing_fence(text)
            if closer then add_part("fence", closer, nil, false) end
            local attachment_gap = M.needs_attachment_gap(text)
            if fallback_text then add_part("attachment", fallback_text, nil, attachment_gap) end
            if card_text then add_part("attachment", card_text, entries, not fallback_text and attachment_gap) end
            prev_tool = false
        elseif block.kind == "question" then
            local editing = state.inline_edit and state.inline_edit.block == block
            local qlines = editing and state.inline_edit.lines or block.lines or { "" }
            if #qlines == 0 then qlines = { "" } end
            local has_header = type(block.header) == "string" and block.header ~= ""
            if has_header then add_part({ kind = "question_header", block = block }, block.header) end
            add_part(block, table.concat(qlines, "\n"))
            prev_tool = false
        elseif block.kind == "question_result" then
            local gap = block.text:find("\n", 1, true) and "\n" or " "
            add_message(block, "<!--" .. gap .. M.comment_safe(block.text) .. gap .. "-->")
            prev_tool = false
        elseif block.kind == "agent" then
            if block.scope then
                local scope_name = tostring(block.scope):gsub("^session:", "")
                add_message(block, "[Session " .. short_session_id(scope_name) .. "]")
            end
            local pending_cards = {}
            local card_key
            local function flush_cards()
                if #pending_cards == 0 then return end
                local card_text, entries = layout_card_group(pending_cards, max_total_w, 0)
                add_part(card_key, card_text, entries)
                pending_cards = {}
                card_key = nil
            end
            for _, seg in ipairs(block.segments or {}) do
                if seg.type == "image" then
                    local cw, ch = preview_cells(seg.att, inline_w, inline_h)
                    if cw and ch then
                        card_key = card_key or seg
                        pending_cards[#pending_cards + 1] = { att = seg.att, cw = cw, ch = ch }
                    else
                        flush_cards()
                        add_part(seg, "[Image]")
                    end
                elseif seg.text and seg.text ~= "" then
                    flush_cards()
                    add_agent_text(seg, M.agent_text(seg, width))
                end
            end
            flush_cards()
            prev_tool = false
        elseif block.kind == "plan" then
            if block.text ~= "" then add_part(block, M.agent_text(block, width)) end
            prev_tool = false
        elseif block.kind == "indicator" then
            local text = tostring(block.text or ""):gsub("%s+", " "):match "^%s*(.-)%s*$"
            if #text > 240 then text = text:sub(1, 237) .. "..." end
            local label = "[" .. text .. "]"
            local previous = parts[#parts]
            if is_indicator(previous) then
                previous.text = previous.text .. " " .. label
            else
                add_message(block, label, false)
            end
            prev_tool = false
        elseif block.worker_link then
            local link = block.worker_link
            local function clean(value)
                if type(value) ~= "string" then return nil end
                value = vim.trim((value:gsub("[%[%]\r\n]+", " ")))
                if value == "" then return nil end
                return value
            end
            local label_parts = { "Worker" }
            for _, field in ipairs { "name", "harness", "model", "effort" } do
                local value = clean(link[field])
                if value then label_parts[#label_parts + 1] = value end
            end
            local uri = link.uri or block.text or ""
            local line = ("[%s](%s)"):format(table.concat(label_parts, " · "), uri)
            local previous = parts[#parts] and parts[#parts].message
            local previous_is_worker = previous and previous.worker_link ~= nil
            add_message(block, line, not previous_is_worker)
            prev_tool = false
        elseif block.kind == "system" then
            local text = tostring(block.text or ""):gsub("%s+", " "):match "^%s*(.-)%s*$"
            if #text > 240 then text = text:sub(1, 237) .. "..." end
            add_message(block, "[" .. text .. "]")
            prev_tool = false
        elseif block.kind == "notice" then
            local text = tostring(block.title or "Notice")
            if block.severity and block.severity ~= "" and block.severity ~= "info" then
                text = tostring(block.severity) .. ": " .. text
            end
            if block.description and block.description ~= "" then
                text = text .. " — " .. tostring(block.description)
            end
            text = one_line(text, 400)
            add_message(block, "[" .. text .. "]")
            prev_tool = false
        elseif block.kind == "compaction" then
            local status = tostring(block.status or "")
            local label
            if status == "in_progress" then
                label = "Compacting context"
            elseif status == "completed" then
                label = "Context compacted"
            else
                label = "Compaction " .. one_line(status ~= "" and status or "updated", 40)
            end
            local _, details = M.message_preview(block, system_notification)
            local body = M.agent_text({ text = table.concat(details, "\n") }, width)
            add_part("compaction", "[" .. label .. "]\n" .. body)
            parts[#parts].message = block
            prev_tool = false
        elseif block.kind == "handoff" then
            local body = tostring(block.text or "")
            if block.source_uri and block.status ~= "in_progress" and body:find "%S" then
                add_message(block, M.agent_text(block, width))
            else
                local from = block.from ~= nil and vim.trim(tostring(block.from)) or ""
                local to = block.to ~= nil and vim.trim(tostring(block.to)) or ""
                local labels = { "Handoff" }
                if from ~= "" then labels[#labels + 1] = from end
                if to ~= "" and to ~= from then labels[#labels + 1] = to end
                add_message(block, "[" .. table.concat(labels, " · ") .. "]")
            end
            prev_tool = false
        elseif block.kind == "subagent" and block.uri then
            local previous = parts[#parts]
            local prev_block = previous
                and (previous.message or (type(previous.key) == "table" and previous.key or nil))
            local grouped = prev_block and (prev_block.kind == "subagent" or prev_block.subagent)
            add_message(block, subagent_header(block), not grouped)
            prev_tool = false
            prev_subagent = true
        elseif block.kind == "session_message" then
            local text = session_message_header(state, block)
            if block.text and block.text ~= "" then text = text .. "\n\n" .. M.agent_text(block, width) end
            local previous = parts[#parts] and parts[#parts].message
            local adjacent = previous and previous.kind == "session_message" and (previous.text or "") == ""
            add_message(block, text, not adjacent)
            prev_tool = false
        elseif block.kind == "tool" then
            local skill = not summary_only and is_skill_tool(block)
            local subagent = not summary_only and block.subagent
            local peer = agents.linked_session(state, block)
            local imgs = tool_images(block)
            local folded = folded_tools[block] ~= nil
            local standalone = not folded and (peer or imgs or subagent or skill)
            local gap
            if skill and prev_skill then
                gap = false
            elseif subagent and prev_subagent then
                gap = false
            elseif standalone then
                gap = true
            else
                gap = not prev_tool
            end
            if folded and not tool_count_at[block] then gap = false end
            local previous = parts[#parts]
            if previous and type(previous.key) == "table" and previous.key.type == "text" then
                previous.text = previous.text:gsub("[\r\n]%s*$", "")
            end
            if tool_count_at[block] then
                add_part({
                    kind = "tool_summary",
                    hidden = tool_count_at[block].hidden,
                }, "<!-- " .. M.comment_safe(tool_count_at[block].text) .. " -->", nil, gap)
                gap = false
            end
            local line = tool_line(block, peer and agents.buffer_name(peer))
            if block.scope then
                local scope_name = tostring(block.scope):gsub("^session:", "")
                line = line:gsub("^<!%-%-%s*", "<!-- " .. short_session_id(scope_name) .. " · ", 1)
            end
            add_part(block, line, nil, gap)
            local status = tostring(block.status or ""):lower()
            local failed = status == "failed" or status == "error" or status == "cancelled" or status == "canceled"
            prev_tool = not standalone and not failed
            prev_skill = skill
            prev_subagent = subagent
            local diff = tool_diff(block)
            if diff then
                add_part({ kind = "tool_diff", block = block }, diff, nil, false)
                prev_tool = false
                prev_skill = false
                prev_subagent = false
            end
            if imgs and #imgs > 0 then
                local cards = {}
                for _, att in ipairs(imgs) do
                    local cw, ch = preview_cells(att, inline_w, inline_h)
                    if cw and ch then cards[#cards + 1] = { att = att, cw = cw, ch = ch } end
                end
                if #cards > 0 then
                    local card_text, entries = layout_card_group(cards, max_total_w, 0)
                    add_part({ kind = "tool_image", block = block }, card_text, entries, false)
                    prev_tool = false
                    prev_skill = false
                    prev_subagent = false
                end
            end
            if folded then prev_tool = true end
        end
    end
    -- A folded tool can span several lines (diff, image cards), so the fold
    -- extent is the line count of the parts it hides, not the tool count.
    local folded_summary
    for _, part in ipairs(parts) do
        local key = part.key
        local kind = type(key) == "table" and key.kind
        if kind == "tool_summary" then
            folded_summary = key
            folded_summary.hidden = 0
        elseif folded_summary then
            local owner = key
            if kind == "tool_diff" or kind == "tool_image" then owner = key.block end
            if folded_tools[owner] then
                folded_summary.hidden = folded_summary.hidden
                    + #vim.split(part.text, "\n", { plain = true })
                    + (part.gap and 1 or 0)
            else
                folded_summary = nil
            end
        end
    end
    local queue_parts = {}
    for _, item in ipairs(state.prompt_queue) do
        local edit = state.inline_edit
        local editing = edit and edit.queue_item == item
        local lines = editing and edit.lines or vim.split(item.text or "", "\n", { plain = true })
        queue_parts[#queue_parts + 1] = { key = item, lines = lines, queue = true, gap = false }
        local fallback_text, card_text, entries = attachment_parts(editing and edit.attachments or item.attachments)
        local attachment_gap = M.needs_attachment_gap(table.concat(lines, "\n"))
        if fallback_text then
            queue_parts[#queue_parts + 1] =
                { key = "attachment", text = fallback_text, gap = attachment_gap, queue = true }
        end
        if card_text then
            for _, entry in ipairs(entries or {}) do
                entry.queue_item = item
            end
            queue_parts[#queue_parts + 1] = {
                key = "attachment",
                text = card_text,
                cards = entries,
                gap = not fallback_text and attachment_gap,
                queue = true,
            }
        end
    end
    local pending_lines = {}
    local pending_entries = {}
    local pending_cards = {}
    local pending_fallback = {}
    for _, att in ipairs(state.attachments or {}) do
        local cw, ch = preview_cells(att, attachment_w, attachment_h)
        if cw and ch then
            pending_cards[#pending_cards + 1] = { att = att, cw = cw, ch = ch }
        else
            pending_fallback[#pending_fallback + 1] = att
        end
    end
    if #pending_cards > 0 then
        local card_text, entries = layout_card_group(pending_cards, max_total_w, 0)
        for _, line in ipairs(vim.split(card_text, "\n", { plain = true })) do
            table.insert(pending_lines, line)
        end
        for _, c in ipairs(entries) do
            pending_entries[#pending_entries + 1] = {
                att = c.att,
                width = c.width,
                height = c.height,
                offset = c.offset,
                x = c.x or 0,
                card = true,
            }
        end
    end
    for _, att in ipairs(pending_fallback) do
        pending_lines[#pending_lines + 1] = "[Image]"
        pending_entries[#pending_entries + 1] = {
            att = att,
            width = 0,
            height = 0,
            offset = #pending_lines - 1,
            x = 0,
            card = false,
        }
    end
    return parts, pending_lines, pending_entries, queue_parts
end

return M
