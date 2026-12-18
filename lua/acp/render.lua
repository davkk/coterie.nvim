local M = {}

local function str_width(text) return vim.api.nvim_strwidth(text) end

function M.comment_safe(text) return (text:gsub("(%-%-!?)>", "%1&gt;")) end

local comment_safe = M.comment_safe

function M.message_preview(block, system_notification)
    local title, body = "System message", block.text or ""
    local fields = {}
    local function field(label, value)
        if value and value ~= vim.NIL and value ~= "" then
            fields[#fields + 1] = label .. ": " .. tostring(value)
        end
    end
    if block.scope then field("Session", block.scope:gsub("^session:", "")) end
    if block.kind == "user" then
        title = "System notification"
        body = system_notification(block, true) or ""
    elseif block.kind == "session_message" then
        title = "Session message"
        field("From", block.sender)
        field("To", block.recipient)
        field("Message ID", block.message_id)
    elseif block.kind == "agent" then
        title = "Session message"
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
        field("Status", block.status)
        field("Error", block.error)
        body = block.summary or ""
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

local function find_backtick_close(s, start_pos, run_len)
    local n = #s
    local p = start_pos
    while p <= n do
        if s:sub(p, p) == "`" then
            local q = p
            while q <= n and s:sub(q, q) == "`" do q = q + 1 end
            if q - p == run_len then return p, q end
            p = q
        else
            p = p + 1
        end
    end
    return nil
end

local function find_backtick_close_chars(chars, start_pos, run_len)
    local n = #chars
    local p = start_pos
    while p <= n do
        if chars[p] == "`" then
            local q = p
            while q <= n and chars[q] == "`" do q = q + 1 end
            if q - p == run_len then return p, q end
            p = q
        else
            p = p + 1
        end
    end
    return nil
end

local function tokenize_inline(text)
    local chars = vim.fn.split(text, "\\zs")
    local tokens, groups, stack = {}, {}, {}
    local next_group = 0
    local function add_text(s)
        if s == "" then return end
        local last = tokens[#tokens]
        if last and not last.kind then
            last.text = last.text .. s
        else
            tokens[#tokens + 1] = { text = s }
        end
    end
    local function new_group(marker)
        next_group = next_group + 1
        groups[next_group] = marker
        return next_group
    end
    local function add_marker(marker, kind, id)
        tokens[#tokens + 1] = { text = marker, kind = kind, group = id, marker = marker }
    end
    local function is_space(ch) return ch == nil or ch:match "%s" ~= nil end
    local function is_punct(ch) return ch ~= nil and ch:match "%p" ~= nil end
    local n = #chars
    local i = 1
    while i <= n do
        local ch = chars[i]
        if ch == "\\" and i < n then
            add_text(ch .. chars[i + 1])
            i = i + 2
        elseif ch == "`" then
            local j = i
            while j <= n and chars[j] == "`" do j = j + 1 end
            local run = j - i
            local marker = table.concat(chars, "", i, j - 1)
            local close_start, close_end = find_backtick_close_chars(chars, j, run)
            local id = new_group(marker)
            add_marker(marker, "open", id)
            if close_start then
                add_text(table.concat(chars, "", j, close_start - 1))
                add_marker(marker, "close", id)
                i = close_end
            else
                add_text(table.concat(chars, "", j, n))
                i = n + 1
            end
        elseif ch == "*" or ch == "_" or ch == "~" then
            local j = i
            while j <= n and chars[j] == ch do j = j + 1 end
            local run = j - i
            local prev_ch = i > 1 and chars[i - 1] or nil
            local next_ch = j <= n and chars[j] or nil
            local prev_space, next_space = is_space(prev_ch), is_space(next_ch)
            local prev_punct, next_punct = is_punct(prev_ch), is_punct(next_ch)
            local left = not next_space and (not next_punct or prev_space or prev_punct)
            local right = not prev_space and (not prev_punct or next_space or next_punct)
            local can_open, can_close = left, right
            if ch == "_" then
                can_open = left and (not right or prev_punct)
                can_close = right and (not left or next_punct)
            elseif ch == "~" and run < 2 then
                can_open, can_close = false, false
            end
            local consumed = 0
            while can_close and consumed < run do
                local top = stack[#stack]
                if not top or top.char ~= ch then break end
                local marker_len = #top.marker
                if consumed + marker_len > run then break end
                local marker = table.concat(chars, "", i + consumed, i + consumed + marker_len - 1)
                if marker ~= top.marker then break end
                add_marker(marker, "close", top.id)
                stack[#stack] = nil
                consumed = consumed + marker_len
            end
            local remaining = run - consumed
            if can_open and remaining > 0 then
                local pos = consumed
                while remaining > 0 do
                    local len
                    if ch == "~" then
                        if remaining < 2 then break end
                        len = 2
                    else
                        len = remaining >= 2 and 2 or 1
                    end
                    local marker = table.concat(chars, "", i + pos, i + pos + len - 1)
                    local id = new_group(marker)
                    local token = { text = marker, kind = "open", group = id, marker = marker }
                    tokens[#tokens + 1] = token
                    stack[#stack + 1] = { id = id, marker = marker, char = ch, token = token }
                    pos = pos + len
                    remaining = remaining - len
                end
                if remaining > 0 then add_text(table.concat(chars, "", i + pos, i + pos + remaining - 1)) end
            elseif remaining > 0 then
                add_text(table.concat(chars, "", i + consumed, j - 1))
            end
            i = j
        else
            add_text(ch)
            i = i + 1
        end
    end
    for _, entry in ipairs(stack) do
        local token = entry.token
        token.kind = nil
        token.group = nil
        token.marker = nil
    end
    return tokens, groups
end

local function wrap_width(text, width)
    if width <= 0 then return { "" } end
    if text == "" then return { "" } end
    local tokens, groups = tokenize_inline(text)
    local items = {}
    for _, token in ipairs(tokens) do
        if token.kind then
            items[#items + 1] = {
                text = token.text,
                open_group = token.kind == "open" and token.group or nil,
                close_group = token.kind == "close" and token.group or nil,
            }
        else
            local buf, cur_space = {}, nil
            local function flush_chunk()
                if #buf == 0 then return end
                items[#items + 1] = { text = table.concat(buf), space = cur_space }
                buf = {}
            end
            for _, ch in ipairs(vim.fn.split(token.text, "\\zs")) do
                local sp = ch:match "%s" ~= nil
                if cur_space == nil then cur_space = sp end
                if sp ~= cur_space then
                    flush_chunk()
                    cur_space = sp
                end
                buf[#buf + 1] = ch
            end
            flush_chunk()
        end
    end
    local units, word = {}, {}
    local function flush_word()
        if #word == 0 then return end
        units[#units + 1] = { word = true, items = word }
        word = {}
    end
    for _, item in ipairs(items) do
        if item.space then
            flush_word()
            local last = units[#units]
            if last and last.space then
                last.text = last.text .. item.text
            else
                units[#units + 1] = { space = true, text = item.text }
            end
        else
            word[#word + 1] = item
        end
    end
    flush_word()
    local function clone_stack(source)
        local copy = {}
        for idx, entry in ipairs(source) do copy[idx] = entry end
        return copy
    end
    local function stack_after(source, items_list)
        local st, copied = source, false
        for _, item in ipairs(items_list) do
            if item.open_group or item.close_group then
                if not copied then
                    st = clone_stack(source)
                    copied = true
                end
                if item.open_group then
                    st[#st + 1] = { id = item.open_group, marker = groups[item.open_group] }
                else
                    for idx = #st, 1, -1 do
                        if st[idx].id == item.close_group then
                            table.remove(st, idx)
                            break
                        end
                    end
                end
            end
        end
        return st
    end
    local function markers_width(st)
        local total = 0
        for _, entry in ipairs(st) do total = total + str_width(entry.marker) end
        return total
    end
    local function markers_text(st, reverse)
        local parts = {}
        if reverse then
            for idx = #st, 1, -1 do parts[#parts + 1] = st[idx].marker end
        else
            for idx = 1, #st do parts[#parts + 1] = st[idx].marker end
        end
        return table.concat(parts)
    end
    local out, line, line_w = {}, {}, 0
    local stack, has_content, pending_space = {}, false, nil
    local function start_line()
        line = {}
        local open = markers_text(stack, false)
        line_w = 0
        if open ~= "" then
            line[1] = open
            line_w = markers_width(stack)
        end
        has_content = false
    end
    local function flush_line()
        if #line == 0 then
            if #out == 0 then out[1] = "" end
            return
        end
        out[#out + 1] = table.concat(line) .. markers_text(stack, true)
        line, line_w, has_content = {}, 0, false
    end
    local function split_word(unit)
        local pieces = {}
        for _, item in ipairs(unit.items) do
            if item.open_group or item.close_group then
                pieces[#pieces + 1] = item
            else
                local chars = vim.fn.split(item.text, "\\zs")
                local k = 1
                while k <= #chars do
                    if chars[k] == "\\" and k < #chars then
                        pieces[#pieces + 1] = { text = chars[k] .. chars[k + 1] }
                        k = k + 2
                    else
                        pieces[#pieces + 1] = { text = chars[k] }
                        k = k + 1
                    end
                end
            end
        end
        pending_space = nil
        for _, piece in ipairs(pieces) do
            local st_after = stack_after(stack, { piece })
            local piece_w = str_width(piece.text)
            if has_content and line_w + piece_w + markers_width(st_after) > width then
                flush_line()
                start_line()
            end
            line[#line + 1] = piece.text
            line_w = line_w + piece_w
            stack = st_after
            has_content = true
        end
    end
    for _, unit in ipairs(units) do
        if unit.space then
            if has_content then pending_space = unit.text end
        else
            local word_text, word_w = {}, 0
            for _, item in ipairs(unit.items) do
                word_text[#word_text + 1] = item.text
                word_w = word_w + str_width(item.text)
            end
            word_text = table.concat(word_text)
            local state_after = stack_after(stack, unit.items)
            local space_w = pending_space and str_width(pending_space) or 0
            if line_w + space_w + word_w + markers_width(state_after) <= width then
                if pending_space then
                    line[#line + 1] = pending_space
                    line_w = line_w + space_w
                end
                pending_space = nil
                line[#line + 1] = word_text
                line_w = line_w + word_w
                stack = state_after
                has_content = true
            else
                if has_content then
                    flush_line()
                    start_line()
                end
                pending_space = nil
                if line_w + word_w + markers_width(state_after) <= width then
                    line[#line + 1] = word_text
                    line_w = line_w + word_w
                    stack = state_after
                    has_content = true
                else
                    split_word(unit)
                end
            end
        end
    end
    flush_line()
    if #out == 0 then out[1] = "" end
    return out
end

local function split_table_row(line)
    local s = vim.trim(line)
    local cells, buf = {}, {}
    local saw_pipe = false
    local i, n = 1, #s
    while i <= n do
        local ch = s:sub(i, i)
        if ch == "\\" and i < n and s:sub(i + 1, i + 1) == "|" then
            buf[#buf + 1] = "|"
            i = i + 2
        elseif ch == "`" then
            local k = i
            while k <= n and s:sub(k, k) == "`" do k = k + 1 end
            local close_start, close_end = find_backtick_close(s, k, k - i)
            if close_start then
                local p = i
                while p < close_end do
                    local c = s:sub(p, p)
                    if c == "\\" and p + 1 < close_end and s:sub(p + 1, p + 1) == "|" then
                        buf[#buf + 1] = "|"
                        p = p + 2
                    else
                        buf[#buf + 1] = c
                        p = p + 1
                    end
                end
                i = close_end
            else
                buf[#buf + 1] = s:sub(i, k - 1)
                i = k
            end
        elseif ch == "|" then
            saw_pipe = true
            cells[#cells + 1] = vim.trim(table.concat(buf))
            buf = {}
            i = i + 1
        else
            buf[#buf + 1] = ch
            i = i + 1
        end
    end
    if not saw_pipe then return nil end
    cells[#cells + 1] = vim.trim(table.concat(buf))
    if cells[1] == "" and s:sub(1, 1) == "|" then table.remove(cells, 1) end
    if #cells > 0 and cells[#cells] == "" and s:sub(-1) == "|" then table.remove(cells) end
    if #cells == 0 then return nil end
    return cells
end

local function table_separator(line, expected)
    local cells = split_table_row(line)
    if not cells or #cells ~= expected then return nil end
    local aligns = {}
    for i, cell in ipairs(cells) do
        if not cell:match "^:?%-+:?$" then return nil end
        local left = cell:sub(1, 1) == ":"
        local right = cell:sub(-1) == ":"
        aligns[i] = left and right and "center" or (right and "right" or "left")
    end
    return aligns
end

local function format_markdown_table(headers, aligns, rows, max_width)
    local n = #headers
    local widths = {}
    for i = 1, n do widths[i] = math.max(1, str_width(headers[i])) end
    for _, row in ipairs(rows) do
        for i = 1, n do widths[i] = math.max(widths[i], str_width(row[i] or "")) end
    end
    local function total_width()
        local sum = 3 * n + 1
        for i = 1, n do sum = sum + widths[i] end
        return sum
    end
    if max_width then
        local excess = total_width() - max_width
        while excess > 0 do
            local widest, index = 0, nil
            for i = 1, n do
                if widths[i] > widest then widest, index = widths[i], i end
            end
            if not index or widest <= 1 then break end
            widths[index] = widest - math.min(excess, math.max(1, math.floor(widest / 2)))
            excess = total_width() - max_width
        end
    end
    local function border(left, mid, right)
        local cells = {}
        for i = 1, n do cells[i] = string.rep("─", widths[i] + 2) end
        return left .. table.concat(cells, mid) .. right
    end
    local function row_lines(cells)
        local wrapped, height = {}, 1
        for i = 1, n do
            wrapped[i] = wrap_width(cells[i] or "", widths[i])
            height = math.max(height, #wrapped[i])
        end
        local out = {}
        for line = 1, height do
            local out_cells = {}
            for i = 1, n do
                local cell = wrapped[i][line] or ""
                local pad = widths[i] - str_width(cell)
                if aligns[i] == "right" then
                    cell = string.rep(" ", pad) .. cell
                elseif aligns[i] == "center" then
                    local left = math.floor(pad / 2)
                    cell = string.rep(" ", left) .. cell .. string.rep(" ", pad - left)
                else
                    cell = cell .. string.rep(" ", pad)
                end
                out_cells[i] = cell
            end
            out[#out + 1] = "│ " .. table.concat(out_cells, " │ ") .. " │"
        end
        return out
    end
    local out = { border("┌", "┬", "┐") }
    vim.list_extend(out, row_lines(headers))
    out[#out + 1] = border("├", "┼", "┤")
    for _, row in ipairs(rows) do vim.list_extend(out, row_lines(row)) end
    out[#out + 1] = border("└", "┴", "┘")
    return out
end

local function fence_token(line)
    local indent, marker, rest = line:match "^(%s*)(```+)(.*)$"
    if not marker then indent, marker, rest = line:match "^(%s*)(~~~+)(.*)$" end
    if not marker or #indent > 3 then return nil end
    if marker:sub(1, 1) == "`" and rest:find("`", 1, true) then return nil end
    return marker:sub(1, 1), #marker, rest
end

local function balance_markdown_fences(text)
    if type(text) ~= "string" or text == "" then return text end
    local fence_char, fence_len = nil, 0
    for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
        local ch, len, rest = fence_token(line)
        if ch then
            if not fence_char then
                fence_char, fence_len = ch, len
            elseif ch == fence_char and len >= fence_len and rest:match "^%s*$" then
                fence_char, fence_len = nil, 0
            end
        end
    end
    if not fence_char then return text end
    local closer = string.rep(fence_char, math.max(3, fence_len))
    return text .. (text:sub(-1) == "\n" and "" or "\n") .. closer
end

local function render_markdown_tables(text, max_width)
    if type(text) ~= "string" or not text:find("|", 1, true) then return text end
    local lines = vim.split(text, "\n", { plain = true })
    local out, fence_char, fence_len = {}, nil, 0
    local i, n = 1, #lines
    while i <= n do
        local line = lines[i]
        local ch, len, rest = fence_token(line)
        if ch then
            if not fence_char then
                fence_char, fence_len = ch, len
            elseif ch == fence_char and len >= fence_len and rest:match "^%s*$" then
                fence_char, fence_len = nil, 0
            end
            out[#out + 1] = line
            i = i + 1
        else
            local headers = not fence_char and split_table_row(line) or nil
            local aligns = headers and i < n and table_separator(lines[i + 1], #headers) or nil
            if aligns then
                local rows = {}
                local j = i + 2
                while j <= n do
                    local cells = lines[j]:find("|", 1, true) and split_table_row(lines[j]) or nil
                    if not cells then break end
                    local row = {}
                    for col = 1, #headers do
                        row[col] = cells[col] or ""
                    end
                    rows[#rows + 1] = row
                    j = j + 1
                end
                vim.list_extend(out, format_markdown_table(headers, aligns, rows, max_width))
                i = j
            else
                out[#out + 1] = line
                i = i + 1
            end
        end
    end
    return table.concat(out, "\n")
end

local function clip(text, max_lines, max_chars)
    if not text then return "" end
    local lines = vim.split(text, "\n", { plain = true })
    local clipped = false
    if #lines > max_lines then
        lines = vim.list_slice(lines, 1, max_lines)
        clipped = true
    end
    local s = table.concat(lines, "\n")
    if #s > max_chars then
        s = s:sub(1, max_chars)
        clipped = true
    end
    if clipped then s = s .. "\n... (truncated)" end
    return s
end

function M.render_lines(env)
    local state = env.state
    local rule_width = env.rule_width
    local preview_cells = env.preview_cells
    local clip = env.clip
    local render_markdown_tables = env.render_markdown_tables
    local layout_card_group = env.layout_card_group
    local agent_preview_cells = env.agent_preview_cells
    local tool_run_summary = env.tool_run_summary
    local one_line = env.one_line
    local tool_line = env.tool_line
    local tool_diff_block = env.tool_diff_block
    local short_session_id = env.short_session_id
    local system_notification = env.system_notification
    local parts = {}
    local function add_part(key, text, cards, gap, edit_lines)
        local previous = parts[#parts]
        parts[#parts + 1] = {
            key = key,
            text = text,
            cards = cards,
            gap = gap ~= false and not (previous and previous.indicator),
            edit_lines = edit_lines,
        }
    end
    local function add_message(block, text)
        add_part("message", text)
        parts[#parts].message = block
    end
    local max_total_w = math.max(8, math.min(72, rule_width() - 2))
    local table_max_w = math.max(20, rule_width() - 2)
    local max_card_w, max_card_h = 5, 2
    local agent_card_w = math.max(5, math.min(28, max_total_w - 2))
    local agent_card_h = 10

    local tool_diffs = {}
    local function tool_diff(block)
        if not tool_diff_block then return nil end
        local cached = tool_diffs[block]
        if cached ~= nil then return cached or nil end
        local text = tool_diff_block(block)
        tool_diffs[block] = text or false
        return text
    end
    local active_blocks = state.blocks
    local tool_count_at = {}
    local tool_run = {}
    local VISIBLE_TOOL_COUNT = 4
    local function flush_tool_run()
        if #tool_run == 0 then return end
        local hidden = #tool_run - VISIBLE_TOOL_COUNT
        if hidden > 0 then
            tool_count_at[tool_run[1]] = {
                text = tool_run_summary(tool_run),
                run_key = tool_run[1],
                hidden = hidden,
            }
        end
        tool_run = {}
    end
    for _, run_block in ipairs(active_blocks) do
        if run_block.kind == "tool" then
            local standalone = run_block.subagent or is_skill_tool(run_block)
            if standalone then flush_tool_run() end
            if not standalone then tool_run[#tool_run + 1] = run_block end
            if standalone or tool_diff(run_block) then flush_tool_run() end
        else
            flush_tool_run()
        end
    end
    flush_tool_run()

    local prev_tool = false
    local prev_skill = false
    for _, block in ipairs(active_blocks) do
        local notice = system_notification(block)
        if block.kind ~= "tool" then prev_skill = false end
        if notice then
            add_message(block, "<!-- " .. comment_safe(notice) .. " -->")
            prev_tool = false
        elseif block.kind == "user" then
            local editing = state.inline_edit and state.inline_edit.block == block
            local text = editing and table.concat(state.inline_edit.lines, "\n") or (block.text or "")
            local cards = {}
            local fallback = {}
            for _, att in ipairs(block.attachments or {}) do
                local cw, ch = preview_cells(att, max_card_w, max_card_h)
                if cw and ch then
                    cards[#cards + 1] = { att = att, cw = cw, ch = ch }
                else
                    table.insert(fallback, "[Image]")
                end
            end
            if not editing and #fallback > 0 then
                text = (text ~= "" and (text .. "\n") or "") .. table.concat(fallback, "\n")
            end
            local text_part = nil
            if editing then
                text_part = text
            elseif text ~= "" or #fallback > 0 or #cards == 0 then
                text_part = balance_markdown_fences(clip(text, 200, 20000))
            end
            local card_text, entries = nil, nil
            if #cards > 0 then
                card_text, entries = layout_card_group(cards, max_total_w, 0)
            end
            local combined = text_part or ""
            if editing and #fallback > 0 then
                if combined ~= "" then combined = combined .. "\n" end
                combined = combined .. table.concat(fallback, "\n")
            end
            if card_text then
                if text_part and (not editing or combined ~= "") then combined = combined .. "\n" end
                local offset_shift = select(2, combined:gsub("\n", ""))
                for _, c in ipairs(entries) do
                    c.offset = c.offset + offset_shift
                end
                combined = combined .. card_text
            end
            local edit_line_count = editing and (select(2, (text_part or ""):gsub("\n", "")) + 1) or nil
            add_part(block, combined, entries, nil, edit_line_count)
            prev_tool = false
        elseif block.kind == "question" then
            local editing = state.inline_edit and state.inline_edit.block == block
            local qlines = editing and state.inline_edit.lines or block.lines or { "" }
            if #qlines == 0 then qlines = { "" } end
            add_part({ kind = "question_header", block = block }, block.header or "<!-- Question -->")
            add_part(block, table.concat(qlines, "\n"), nil, false, editing and #qlines or nil)
            prev_tool = false
        elseif block.kind == "agent" then
            if block.scope then
                local scope_name = tostring(block.scope):gsub("^session:", "")
                add_message(block, "<!-- Session " .. comment_safe(short_session_id(scope_name)) .. " -->")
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
                    local cw, ch = agent_preview_cells(seg.att, agent_card_w, agent_card_h)
                    if cw and ch then
                        card_key = card_key or seg
                        pending_cards[#pending_cards + 1] = { att = seg.att, cw = cw, ch = ch }
                    else
                        flush_cards()
                        add_part(seg, "[Image]")
                    end
                elseif seg.text and seg.text ~= "" then
                    flush_cards()
                    add_part(seg, render_markdown_tables(balance_markdown_fences(seg.text), table_max_w))
                end
            end
            flush_cards()
            prev_tool = false
        elseif block.kind == "plan" then
            if block.text ~= "" then
                add_part(block, render_markdown_tables(balance_markdown_fences(block.text), table_max_w))
            end
            prev_tool = false
        elseif block.kind == "indicator" then
            local text = tostring(block.text or ""):gsub("%s+", " "):match "^%s*(.-)%s*$"
            if #text > 240 then text = text:sub(1, 237) .. "..." end
            local label = "[" .. text .. "]"
            local previous = parts[#parts]
            if previous and previous.indicator then
                previous.indicator = previous.indicator .. " " .. label
            else
                add_part(block, "", nil, false)
                parts[#parts].indicator = label
            end
            prev_tool = false
        elseif block.kind == "system" then
            local text = tostring(block.text or ""):gsub("%s+", " "):match "^%s*(.-)%s*$"
            if #text > 240 then text = text:sub(1, 237) .. "..." end
            add_message(block, "<!-- " .. comment_safe(text) .. " -->")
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
            add_message(block, "<!-- " .. comment_safe(text) .. " -->")
            prev_tool = false
        elseif block.kind == "compaction" then
            local label = "Compaction · " .. tostring(block.status or "updated")
            if block.error and block.error ~= "" then label = label .. " · " .. tostring(block.error) end
            label = one_line(label, 300)
            local text = "<!-- " .. comment_safe(label) .. " -->"
            if block.summary and block.summary ~= "" then
                text = text .. "\n\n" .. render_markdown_tables(balance_markdown_fences(block.summary), table_max_w)
            end
            add_message(block, text)
            prev_tool = false
        elseif block.kind == "session_message" then
            local header = "<!-- Session message"
            if block.sender then header = header .. " · from " .. comment_safe(short_session_id(block.sender)) end
            if block.recipient then header = header .. " to " .. comment_safe(short_session_id(block.recipient)) end
            header = header .. " -->"
            local text = header
            if block.text and block.text ~= "" then
                text = text .. "\n\n" .. render_markdown_tables(balance_markdown_fences(block.text), table_max_w)
            end
            add_message(block, text)
            prev_tool = false
        elseif block.kind == "tool" then
            local skill = is_skill_tool(block)
            local standalone = block.subagent or skill
            local gap
            if skill and prev_skill then
                gap = false
            elseif standalone then
                gap = true
            else
                gap = not prev_tool
            end
            local previous = parts[#parts]
            if previous and type(previous.key) == "table" and previous.key.type == "text" then
                previous.text = previous.text:gsub("[\r\n]%s*$", "")
            end
            if tool_count_at[block] then
                add_part({
                    kind = "tool_summary",
                    run_key = tool_count_at[block].run_key,
                    hidden = tool_count_at[block].hidden,
                }, "<!-- " .. comment_safe(tool_count_at[block].text) .. " -->", nil, gap)
                gap = false
            end
            local line = tool_line(block)
            if block.scope then
                local scope_name = tostring(block.scope):gsub("^session:", "")
                line = line:gsub("^<!%-%-%s*", "<!-- " .. short_session_id(scope_name) .. " · ", 1)
            end
            add_part(block, line, nil, gap)
            prev_tool = not standalone
            prev_skill = skill
            local diff = tool_diff(block)
            if diff then
                add_part({ kind = "tool_diff", block = block }, diff, nil, false)
                prev_tool = false
                prev_skill = false
            end
        end
    end
    local pending_lines = {}
    local pending_entries = {}
    local pending_cards = {}
    local pending_fallback = {}
    for _, att in ipairs(state.attachments or {}) do
        local cw, ch = preview_cells(att, max_card_w, max_card_h)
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
    return parts, pending_lines, pending_entries
end

M.clip = clip
M.render_markdown_tables = render_markdown_tables

return M
