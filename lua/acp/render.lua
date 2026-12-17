local M = {}

local function str_width(text) return vim.api.nvim_strwidth(text) end

function M.comment_safe(text) return (text:gsub("(%-%-!?)>", "%1&gt;")) end

local comment_safe = M.comment_safe

local function wrap_width(text, width)
    if width <= 0 then return { "" } end
    if str_width(text) <= width then return { text } end
    local chunks, cur, cur_space = {}, {}, nil
    local function flush_chunk()
        if #cur == 0 then return end
        local chunk = table.concat(cur)
        chunks[#chunks + 1] = { text = chunk, space = cur_space, width = str_width(chunk) }
        cur = {}
    end
    for _, ch in ipairs(vim.fn.split(text, "\\zs")) do
        local is_space = ch:match "%s" ~= nil
        if cur_space == nil then cur_space = is_space end
        if is_space ~= cur_space then
            flush_chunk()
            cur_space = is_space
        end
        cur[#cur + 1] = ch
    end
    flush_chunk()
    local out, line, line_w = {}, {}, 0
    local function flush_line()
        out[#out + 1] = table.concat(line)
        line, line_w = {}, 0
    end
    local function append_to_line(text, chunk_w)
        line[#line + 1] = text
        line_w = line_w + chunk_w
    end
    local pending_space = nil
    for _, chunk in ipairs(chunks) do
        if chunk.space then
            if #line > 0 then pending_space = chunk end
        else
            local space_w = pending_space and pending_space.width or 0
            if line_w + space_w + chunk.width <= width then
                if pending_space then append_to_line(pending_space.text, pending_space.width) end
                append_to_line(chunk.text, chunk.width)
                pending_space = nil
            else
                if #line > 0 then flush_line() end
                pending_space = nil
                if chunk.width <= width then
                    append_to_line(chunk.text, chunk.width)
                else
                    local part, part_w = {}, 0
                    for _, ch in ipairs(vim.fn.split(chunk.text, "\\zs")) do
                        local cw = str_width(ch)
                        if part_w + cw > width and #part > 0 then
                            out[#out + 1] = table.concat(part)
                            part, part_w = {}, 0
                        end
                        part[#part + 1] = ch
                        part_w = part_w + cw
                    end
                    line, line_w = part, part_w
                end
            end
        end
    end
    if #line > 0 or #out == 0 then flush_line() end
    return out
end

local function split_table_row(line)
    local s = vim.trim(line)
    local cells, buf = {}, {}
    local in_code, saw_pipe = false, false
    local i, n = 1, #s
    while i <= n do
        local ch = s:sub(i, i)
        if ch == "\\" and i < n and s:sub(i + 1, i + 1) == "|" then
            buf[#buf + 1] = "|"
            i = i + 2
        elseif ch == "`" then
            in_code = not in_code
            buf[#buf + 1] = ch
            i = i + 1
        elseif ch == "|" and not in_code then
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

local function render_markdown_tables(text, max_width)
    if type(text) ~= "string" or not text:find("|", 1, true) then return text end
    local lines = vim.split(text, "\n", { plain = true })
    local out, fenced = {}, false
    local i, n = 1, #lines
    while i <= n do
        local line = lines[i]
        if line:match "^%s*```" or line:match "^%s*~~~" then
            fenced = not fenced
            out[#out + 1] = line
            i = i + 1
        else
            local headers = not fenced and split_table_row(line) or nil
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
    local function add_part(key, text, cards, gap, edit_lines, label)
        parts[#parts + 1] = {
            key = key,
            text = text,
            cards = cards,
            gap = gap ~= false,
            edit_lines = edit_lines,
            label = label,
        }
    end
    local function rule_line(label)
        local width = math.max(1, rule_width())
        local inner = " " .. label .. " "
        if vim.api.nvim_strwidth(inner) >= width then return label end
        local rest = width - vim.api.nvim_strwidth(inner)
        local left = math.floor(rest / 2)
        return string.rep("─", left) .. inner .. string.rep("─", rest - left)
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
    local active_blocks = {}
    for _, block in ipairs(state.blocks) do
        if not block.pending_local then active_blocks[#active_blocks + 1] = block end
    end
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
            if run_block.subagent then flush_tool_run() end
            tool_run[#tool_run + 1] = run_block
            if run_block.subagent or tool_diff(run_block) then flush_tool_run() end
        else
            flush_tool_run()
        end
    end
    flush_tool_run()

    local prev_tool = false
    for _, block in ipairs(active_blocks) do
        local notice = system_notification(block)
        if notice then
            add_part("notification", "<!-- " .. comment_safe(notice) .. " -->")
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
                text_part = render_markdown_tables(clip(text, 200, 20000), table_max_w)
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
        elseif block.kind == "agent" then
            if block.scope then
                local scope_name = tostring(block.scope):gsub("^session:", "")
                add_part(block, "<!-- Session " .. short_session_id(scope_name) .. " -->")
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
                    add_part(seg, render_markdown_tables(seg.text, table_max_w))
                end
            end
            flush_cards()
            prev_tool = false
        elseif block.kind == "plan" then
            if block.text ~= "" then add_part(block, render_markdown_tables(block.text, table_max_w)) end
            prev_tool = false
        elseif block.kind == "separator" then
            local label = one_line(block.text or "", 240)
            add_part(block, rule_line(label), nil, nil, nil, label)
            prev_tool = false
        elseif block.kind == "turn_end" then
            local reason = one_line(tostring(block.reason or "unknown"), 80)
            local label = "turn ended: " .. reason
            add_part(block, rule_line(label), nil, nil, nil, label)
            prev_tool = false
        elseif block.kind == "system" then
            local text = tostring(block.text or ""):gsub("%s+", " "):match "^%s*(.-)%s*$"
            if #text > 240 then text = text:sub(1, 237) .. "..." end
            add_part(block, "<!-- " .. comment_safe(text) .. " -->")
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
            add_part(block, "<!-- " .. comment_safe(text) .. " -->")
            prev_tool = false
        elseif block.kind == "compaction" then
            local label = "Compaction · " .. tostring(block.status or "updated")
            if block.error and block.error ~= "" then label = label .. " · " .. tostring(block.error) end
            label = one_line(label, 300)
            local text = "<!-- " .. comment_safe(label) .. " -->"
            if block.summary and block.summary ~= "" then
                text = text .. "\n\n" .. render_markdown_tables(block.summary, table_max_w)
            end
            add_part(block, text)
            prev_tool = false
        elseif block.kind == "session_message" then
            local header = "<!-- Session message"
            if block.sender then header = header .. " · from " .. short_session_id(block.sender) end
            if block.recipient then header = header .. " to " .. short_session_id(block.recipient) end
            header = header .. " -->"
            local text = header
            if block.text and block.text ~= "" then
                text = text .. "\n\n" .. render_markdown_tables(block.text, table_max_w)
            end
            add_part(block, text)
            prev_tool = false
        elseif block.kind == "tool" then
            local gap = not prev_tool
            local previous = parts[#parts]
            if previous and type(previous.key) == "table" and previous.key.type == "text" then
                previous.text = previous.text:gsub("[\r\n]%s*$", "")
            end
            if tool_count_at[block] then
                add_part({
                    kind = "tool_summary",
                    run_key = tool_count_at[block].run_key,
                    hidden = tool_count_at[block].hidden,
                }, "<!-- " .. tool_count_at[block].text .. " -->", nil, gap)
                gap = false
            end
            local line = tool_line(block)
            if block.scope then
                local scope_name = tostring(block.scope):gsub("^session:", "")
                line = line:gsub("^<!%-%-%s*", "<!-- " .. short_session_id(scope_name) .. " · ", 1)
            end
            add_part(block, line, nil, gap)
            prev_tool = true
            local diff = tool_diff(block)
            if diff then
                add_part({ kind = "tool_diff", block = block }, diff, nil, false)
                prev_tool = false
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
