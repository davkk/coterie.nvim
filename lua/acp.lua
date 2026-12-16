local clipboard_image = require("acp_clipboard").read
local rewind = require "acp_rewind"

local M = {}
local sessions = {}
local named_sessions = {}
local harness_options_cache = {}
local session_caches = {}
local session_list_cache = {}
local last
local session_token_seq = 0
local create_child_session
local ensure_control_server

local function next_session_token()
    session_token_seq = session_token_seq + 1
    return ("acp-%d-%d"):format(vim.fn.getpid(), session_token_seq)
end

local function notify_sidebar()
    local ok, sidebar = pcall(require, "acp_sidebar")
    if ok and sidebar and sidebar.schedule_refresh then pcall(sidebar.schedule_refresh) end
end

local function is_sidebar_buf(buf)
    return type(buf) == "number" and vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].filetype == "acp-sidebar"
end

local function is_sidebar_win(win)
    return type(win) == "number" and vim.api.nvim_win_is_valid(win) and is_sidebar_buf(vim.api.nvim_win_get_buf(win))
end

local function normal_window(win)
    if type(win) ~= "number" or not vim.api.nvim_win_is_valid(win) then return false end
    local cfg = vim.api.nvim_win_get_config(win)
    return cfg.relative == "" and not is_sidebar_win(win)
end

local function rightmost_normal_window(tab)
    local best, bestcol = 0, -1
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab or 0)) do
        if normal_window(win) then
            local col = vim.api.nvim_win_get_position(win)[2]
            if col >= bestcol then
                best, bestcol = win, col
            end
        end
    end
    return best
end

local function fallback_main_window()
    local cur = vim.api.nvim_get_current_win()
    if normal_window(cur) then return cur end
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if normal_window(win) then return win end
    end
    return vim.api.nvim_get_current_win()
end

local function format_tokens(n)
    n = tonumber(n)
    if not n then return nil end
    if n >= 1000000 then return ("%.1fM"):format(n / 1000000) end
    if n >= 1000 then return ("%.1fk"):format(n / 1000) end
    return tostring(math.floor(n))
end

local function format_duration(seconds)
    seconds = math.max(0, math.floor(tonumber(seconds) or 0))
    if seconds < 60 then return ("%ds"):format(seconds) end
    if seconds < 3600 then return ("%dm"):format(math.floor(seconds / 60)) end
    return ("%dh"):format(math.floor(seconds / 3600))
end

local function normalize_harness_cmd(cmd)
    if type(cmd) == "string" then cmd = vim.fn.split(cmd) end
    if type(cmd) ~= "table" or #cmd == 0 then return nil end
    local out = {}
    for _, part in ipairs(cmd) do
        if type(part) ~= "string" then return nil end
        out[#out + 1] = part
    end
    return out
end

local function configured_harnesses()
    local raw = vim.g.coterie
    local list = {}
    if type(raw) ~= "table" then return list end
    local names = vim.tbl_keys(raw)
    table.sort(names)
    for _, name in ipairs(names) do
        if type(name) == "string" and name ~= "" then
            local cmd = normalize_harness_cmd(raw[name])
            if cmd then list[#list + 1] = { name = name, cmd = cmd } end
        end
    end
    return list
end

local function harness_command(name)
    if type(name) ~= "string" then return nil end
    for _, harness in ipairs(configured_harnesses()) do
        if harness.name == name then return vim.deepcopy(harness.cmd) end
    end
end

local function normalize_cwd(path)
    if not path or path == "" then return vim.fn.getcwd() end
    local abs = vim.fn.fnamemodify(path, ":p")
    if #abs > 1 then abs = abs:gsub("/+$", "") end
    return abs
end

local function new_session(on_wipe, on_sessions)
    local M = {}
    local uv = vim.uv or vim.loop

    local state = {
        job = nil,
        buf = nil,
        host_win = nil,
        composer_mark = nil,
        card_mark = nil,
        image_geometry = nil,
        cmd = nil,
        cwd = nil,
        status = "idle",
        session_id = nil,
        session_title = nil,
        agent_info = nil,
        blocks = {},
        tools = {},
        pending = {},
        next_id = 0,
        prompt_queue = {},
        queue_rows = {},
        queue_start = nil,
        queue_edit = nil,
        undo_floor = 0,
        render_undo = {},
        prompt_in_flight = false,
        render_pending = false,
        stderr = {},
        attachments = {},
        agent_capabilities = nil,
        image_lines = {},
        image_cards = {},
        drawn_images = {},
        preview = nil,
        img_supported = nil,
        pending_rows = {},
        transcript = {},
        user_rows = {},
        tool_rows = {},
        tool_fold_ranges = {},
        expanded_tool_runs = {},
        edit_target = nil,
        inline_edit = nil,
        rendering = false,
        rewind_pending = nil,
        image_refresh_pending = false,
        activity = nil,
        activity_timer = nil,
        activity_frame = 0,
        turn_seq = 0,
        plan_block = nil,
        config_options = {},
        slash_items = {},
        config_seq = 0,
        loading = false,
        name = nil,
        harness = nil,
        token = next_session_token(),
        external = false,
        parent_session_id = nil,
        parent_address = nil,
        depth = 0,
        children = {},
        usage = nil,
        background_tasks = {},
        compactions = {},
        preferred_win = nil,
        closed_blocks = {},
        updated_at = os.time(),
        started_at = os.time(),
        turn_model_value = nil,
        turn_model_label = nil,
        turn_effort_value = nil,
        turn_effort_label = nil,
        bg_timer = nil,
    }

    local NS_RULE = vim.api.nvim_create_namespace "acp_rule"
    local NS_INPUT = vim.api.nvim_create_namespace "acp_input"
    local NS_QUEUE = vim.api.nvim_create_namespace "acp_queue"
    local NS_USER = vim.api.nvim_create_namespace "acp_user"
    local NS_SEPARATOR = vim.api.nvim_create_namespace "acp_separator"
    local NS_REGION = vim.api.nvim_create_namespace "acp_region"
    local SPINNER = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

    local ensure_buffer
    local submit_prompt
    local submit_inline_edit
    local cancel_inline_edit
    local update_input_decorations
    local focus_prompt
    local close_preview
    local refresh_inline_images
    local schedule_inline_refresh
    local setup_buffer_events
    local sync_rule
    local flush_prompts
    local maybe_track_background
    local find_child
    local apply_session_update
    local handle_child_notification
    local handle_update
    local register_view
    local unregister_view
    local show_split
    local rule_width

    local function json_text(v)
        local ok, s = pcall(vim.json.encode, v)
        if ok then return s end
        return vim.inspect(v)
    end

    local function stop_activity_timer()
        if state.activity_timer then
            state.activity_timer:stop()
            state.activity_timer:close()
            state.activity_timer = nil
        end
    end

    local function set_activity(kind)
        if state.activity == kind then return end
        state.activity = kind
        if kind then
            state.activity_frame = 0
            if not state.activity_timer then
                local uv = vim.uv or vim.loop
                state.activity_timer = uv.new_timer()
                state.activity_timer:start(
                    120,
                    120,
                    vim.schedule_wrap(function()
                        if not state.activity then
                            stop_activity_timer()
                            return
                        end
                        state.activity_frame = state.activity_frame + 1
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

    local function format_size(n)
        if n >= 1024 * 1024 then return ("%.1f MB"):format(n / (1024 * 1024)) end
        if n >= 1024 then return ("%.1f KB"):format(n / 1024) end
        return tostring(n) .. " B"
    end

    local function png_dimensions(raw)
        if type(raw) ~= "string" or #raw < 24 then return nil end
        if raw:sub(1, 8) ~= "\137PNG\r\n\26\n" then return nil end
        local function u32(pos)
            local a, b, c, d = raw:byte(pos, pos + 3)
            if not a then return nil end
            return ((a * 256 + b) * 256 + c) * 256 + d
        end
        local w, h = u32(17), u32(21)
        if not w or not h or w == 0 or h == 0 then return nil end
        return w, h
    end

    local function preview_cells(att, max_w, max_h)
        local raw = att.raw or (att.data and vim.base64.decode(att.data))
        if not raw then return nil end
        local w, h = png_dimensions(raw)
        if not w or not h then return nil end
        return max_w, max_h
    end

    local function agent_preview_cells(att, max_w, max_h)
        local raw = att.raw or (att.data and vim.base64.decode(att.data))
        if not raw then return nil end
        local w, h = png_dimensions(raw)
        if not w or not h then return nil end
        local cw, ch
        if max_h * 2 * (w / h) > max_w then
            cw = max_w
            ch = math.max(1, math.floor(cw * (h / w) / 2 + 0.5))
        else
            ch = max_h
            cw = math.max(1, math.floor(ch * 2 * (w / h) + 0.5))
        end
        ch = math.max(1, math.min(ch, max_h))
        cw = math.max(1, math.min(cw, max_w))
        return cw, ch
    end

    local function cover_png(raw, tw, th)
        local w, h = png_dimensions(raw)
        if not w or not h then return nil end
        local wider = w * th > h * tw
        local crop_w = wider and math.max(1, math.min(w, math.floor(h * tw / th + 0.5))) or w
        local crop_h = wider and h or math.max(1, math.min(h, math.floor(w * th / tw + 0.5)))
        if crop_w == w and crop_h == h and w <= tw and h <= th then return raw end
        local im = vim.fn.executable "magick" == 1 and "magick" or (vim.fn.executable "convert" == 1 and "convert")
        if im then
            local size = ("%dx%d"):format(tw, th)
            local ok, res = pcall(
                function()
                    return vim.system({
                        im,
                        "png:-",
                        "-gravity",
                        "center",
                        "-resize",
                        size .. "^",
                        "-extent",
                        size,
                        "png:-",
                    }, { stdin = raw, text = false }):wait()
                end
            )
            if ok and res and res.code == 0 and res.stdout and png_dimensions(res.stdout) then return res.stdout end
        end
        if vim.fn.executable "sips" == 1 then
            local tmp_in = vim.fn.tempname() .. ".png"
            local tmp_out = vim.fn.tempname() .. ".png"
            local ok, out = pcall(function()
                local f = assert(io.open(tmp_in, "wb"))
                f:write(raw)
                f:close()
                local function run(argv)
                    local res = vim.system(argv, { text = false }):wait()
                    return res and res.code == 0
                end
                local done
                if crop_w > tw or crop_h > th then
                    local flag = wider and "--resampleHeight" or "--resampleWidth"
                    local val = tostring(wider and th or tw)
                    done = run { "sips", flag, val, tmp_in, "--out", tmp_out }
                        and run { "sips", "-c", tostring(th), tostring(tw), tmp_out }
                else
                    done = run { "sips", "-c", tostring(crop_h), tostring(crop_w), tmp_in, "--out", tmp_out }
                end
                if not done then return nil end
                local rf = assert(io.open(tmp_out, "rb"))
                local data = rf:read "*a"
                rf:close()
                return data
            end)
            pcall(os.remove, tmp_in)
            pcall(os.remove, tmp_out)
            if ok and type(out) == "string" and png_dimensions(out) then return out end
        end
        if vim.fn.executable "ffmpeg" == 1 then
            local ok, res = pcall(
                function()
                    return vim.system({
                        "ffmpeg",
                        "-v",
                        "error",
                        "-f",
                        "png_pipe",
                        "-i",
                        "pipe:0",
                        "-vf",
                        ("scale=%d:%d:force_original_aspect_ratio=increase,crop=%d:%d"):format(tw, th, tw, th),
                        "-f",
                        "image2pipe",
                        "-vcodec",
                        "png",
                        "pipe:1",
                    }, { stdin = raw, text = false }):wait()
                end
            )
            if ok and res and res.code == 0 and res.stdout and png_dimensions(res.stdout) then return res.stdout end
        end
        return nil
    end

    local thumbnail_raw
    local function display_raw(att, cw, ch)
        if att.thumbnail then return thumbnail_raw(att, cw, ch) end
        return att.raw or (att.data and vim.base64.decode(att.data))
    end

    thumbnail_raw = function(att, cw, ch)
        local tw = math.max(1, cw or 5) * 40
        local th = math.max(1, ch or 2) * 80
        local key = tw .. "x" .. th
        att._thumbs = att._thumbs or {}
        if att._thumbs[key] then return att._thumbs[key] end
        local raw = att.raw or (att.data and vim.base64.decode(att.data))
        if not raw then return nil end
        local thumb = att.mime == "image/png" and cover_png(raw, tw, th) or nil
        att._thumbs[key] = thumb or raw
        return att._thumbs[key]
    end

    local function card_lines(att, cw, ch)
        local label = (" image · %s "):format(format_size(att.bytes or #(att.raw or "")))
        local label_w = vim.fn.strdisplaywidth(label)
        if label_w > cw then
            label = " image "
            label_w = vim.fn.strdisplaywidth(label)
        end
        if label_w > cw then
            label = ""
            label_w = 0
        end
        local top = "┌" .. label .. string.rep("─", cw - label_w) .. "┐"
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
        if att and att._img_id then
            pcall(vim.ui.img.del, att._img_id)
            att._img_id = nil
            att._img_key = nil
        end
    end

    local function reset_inline_images()
        for att in pairs(state.drawn_images or {}) do
            drop_pending_image(att)
        end
        state.drawn_images = {}
        state.image_geometry = nil
    end

    local function clear_pending_images(list)
        for _, att in ipairs(list or {}) do
            drop_pending_image(att)
        end
    end

    local function clear_all_images()
        clear_pending_images(state.attachments)
        for _, block in ipairs(state.blocks or {}) do
            if block.attachments then clear_pending_images(block.attachments) end
            for _, seg in ipairs(block.segments or {}) do
                if seg.type == "image" and seg.att then drop_pending_image(seg.att) end
            end
        end
    end

    local function card_row_under_cursor(rows, base)
        local cur = vim.api.nvim_win_get_cursor(0)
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

    local function mark_composer(buf, row)
        state.composer_mark = vim.api.nvim_buf_set_extmark(buf, NS_REGION, row, 0, {
            id = state.composer_mark,
            right_gravity = false,
        })
    end

    local function draft_range(buf)
        local count = vim.api.nvim_buf_line_count(buf)
        local composer = vim.api.nvim_buf_get_extmark_by_id(buf, NS_REGION, state.composer_mark, {})
        local cards = state.card_mark and vim.api.nvim_buf_get_extmark_by_id(buf, NS_REGION, state.card_mark, {})
        local finish = cards and cards[1] or count
        -- Joining across the separator leaves the joined line in the transcript.
        local start = math.min(composer[1] + (composer[2] > 0 and 1 or 0), finish)
        return start, finish
    end

    local function set_lines(buf, first, last, lines)
        local modifiable = vim.bo[buf].modifiable
        if not modifiable then vim.bo[buf].modifiable = true end
        local ok, err = pcall(vim.api.nvim_buf_set_lines, buf, first, last, false, lines)
        if not modifiable then vim.bo[buf].modifiable = false end
        if not ok then error(err) end
    end

    local function draft_has_cursor(buf)
        local start, finish = draft_range(buf)
        local row = vim.api.nvim_win_get_cursor(0)[1]
        return row > start and row <= finish
    end

    local function inline_range()
        local edit = state.inline_edit
        if not edit or not edit.first then return nil end
        local count = edit.nlines or #edit.lines
        return edit.first, edit.first + count
    end

    local function in_inline_edit(buf)
        local edit = state.inline_edit
        if not edit or vim.api.nvim_get_current_buf() ~= buf then return false end
        local first, last = inline_range()
        if not first then return false end
        local row = vim.api.nvim_win_get_cursor(0)[1] - 1
        return row >= first and row < last
    end

    local function sync_editability(buf)
        if vim.api.nvim_get_current_buf() == buf then
            vim.bo[buf].modifiable = not state.rewind_pending
                and not state.read_only
                and (draft_has_cursor(buf) or in_inline_edit(buf))
        end
    end

    local function ensure_draft(buf)
        local start, finish = draft_range(buf)
        if start == finish then
            set_lines(buf, start, start, { "" })
            mark_composer(buf, start)
            finish = start + 1
        end
        return start, finish
    end

    local function pending_card_under_cursor()
        local _, finish = draft_range(state.buf)
        return card_row_under_cursor(state.pending_rows, finish)
    end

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

    local function str_width(text) return vim.api.nvim_strwidth(text) end

    local function truncate_width(text, width)
        if width <= 0 then return "" end
        if str_width(text) <= width then return text end
        if width <= 3 then return string.rep(".", width) end
        local out, used = {}, 0
        for _, ch in ipairs(vim.fn.split(text, "\\zs")) do
            local cw = str_width(ch)
            if used + cw > width - 3 then break end
            out[#out + 1] = ch
            used = used + cw
        end
        return table.concat(out) .. "..."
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
        local function row_line(cells)
            local out = {}
            for i = 1, n do
                local cell = truncate_width(cells[i] or "", widths[i])
                local pad = widths[i] - str_width(cell)
                if aligns[i] == "right" then
                    cell = string.rep(" ", pad) .. cell
                elseif aligns[i] == "center" then
                    local left = math.floor(pad / 2)
                    cell = string.rep(" ", left) .. cell .. string.rep(" ", pad - left)
                else
                    cell = cell .. string.rep(" ", pad)
                end
                out[i] = cell
            end
            return "│ " .. table.concat(out, " │ ") .. " │"
        end
        local out = { border("┌", "┬", "┐"), row_line(headers), border("├", "┼", "┤") }
        for _, row in ipairs(rows) do out[#out + 1] = row_line(row) end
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

    local function transport_job()
        local conn = state.connection
        if conn then return conn.job end
        return state.job
    end

    local function send_raw(msg)
        local job = transport_job()
        if not job then return false end
        local ok, encoded = pcall(vim.json.encode, msg)
        if not ok then return false end
        return vim.fn.chansend(job, encoded .. "\n") > 0
    end

    local function request(method, params, on_result)
        local target = state.connection or state
        target.next_id = (target.next_id or 0) + 1
        local id = target.next_id
        if on_result then
            target.pending = target.pending or {}
            target.pending[id] = on_result
        end
        send_raw { jsonrpc = "2.0", id = id, method = method, params = params }
        return id
    end

    local function cancel_request(id)
        local target = state.connection or state
        if target.pending then target.pending[id] = nil end
    end

    local function notify(method, params) send_raw { jsonrpc = "2.0", method = method, params = params } end

    local function add_system(text)
        local last = state.blocks[#state.blocks]
        if last and last.kind == "system" and last.text == text then return end
        table.insert(state.blocks, { kind = "system", text = text })
        M.schedule_render()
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

    local function option_id(opt) return opt and (opt.id or opt.configId) end

    local function option_choices(opt)
        if not opt then return {} end
        if opt.type == "boolean" then
            return {
                { value = false, name = "off" },
                { value = true, name = "on" },
            }
        end
        return flatten_config_options(opt)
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
                if option_id(opt) == id then return opt end
            end
        end
    end

    local function option_label(opt)
        if not opt then return nil end
        for _, item in ipairs(option_choices(opt)) do
            if item.value == opt.currentValue then return tostring(item.name or item.value) end
        end
        if opt.currentValue ~= nil then return tostring(opt.currentValue) end
        return nil
    end

    local function model_option() return find_config_option("model", "model") end

    local function reasoning_option()
        local thinking_toggle
        for _, opt in ipairs(state.config_options or {}) do
            if opt.category == "thought_level" then
                if option_id(opt) ~= "thinking" then return opt end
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

    local function reasoning_label() return option_label(reasoning_option()) end

    local function resolve_option_choice(opt, wanted)
        if not opt or wanted == nil or wanted == vim.NIL then return nil end
        local query = vim.trim(tostring(wanted))
        if query == "" then return nil end
        local choices = option_choices(opt)
        if #choices == 0 then return nil end
        local lower = query:lower()
        for _, item in ipairs(choices) do
            if tostring(item.value) == query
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

    local function config_choices()
        local function summarize(opt)
            if not opt then return nil end
            local out = {}
            for _, item in ipairs(option_choices(opt)) do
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

    local function chunk_text(content)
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

    local function message_text(content)
        if type(content) == "string" then return content end
        if type(content) ~= "table" then return "" end
        if content.type then return chunk_text(content) end
        local parts = {}
        for _, item in ipairs(content) do
            table.insert(parts, chunk_text(item))
        end
        return table.concat(parts, "")
    end

    local function normalize_message_id(id)
        if id == vim.NIL then return nil end
        return id
    end

    local function message_block(role, message_id, new_message, scope)
        message_id = normalize_message_id(message_id)
        local block = state.blocks[#state.blocks]
        if
            new_message
            or not block
            or block.kind ~= role
            or block.scope ~= scope
            or normalize_message_id(block.message_id) ~= message_id
            or block.closed
        then
            block = { kind = role, message_id = message_id, text = "", segments = {}, scope = scope }
            table.insert(state.blocks, block)
        end
        return block
    end

    local function close_agent_blocks()
        for _, block in ipairs(state.blocks) do
            if block.kind == "agent" then block.closed = true end
        end
    end

    local function make_image_attachment(content)
        if type(content) ~= "table" or content.type ~= "image" or not content.data then return nil end
        local raw = vim.base64.decode(content.data)
        return {
            mime = content.mimeType or "image/png",
            raw = raw,
            data = content.data,
            bytes = #raw,
            thumbnail = false,
        }
    end

    local function content_items(content)
        if type(content) == "string" then return { { type = "text", text = content } } end
        if type(content) == "table" then
            if content.type or content.text then return { content } end
            return content
        end
        return {}
    end

    local function append_user_content(block, content)
        for _, item in ipairs(content_items(content)) do
            if type(item) == "table" and item.type == "image" then
                local att = make_image_attachment(item)
                if att then
                    att.thumbnail = true
                    block.attachments = block.attachments or {}
                    block.attachments[#block.attachments + 1] = att
                end
            else
                local text = chunk_text(item)
                if text ~= "" then block.text = block.text .. text end
            end
        end
    end

    local function append_agent_content(block, content)
        block.segments = block.segments or {}
        for _, item in ipairs(content_items(content)) do
            if type(item) == "table" and item.type == "image" then
                local att = make_image_attachment(item)
                if att then block.segments[#block.segments + 1] = { type = "image", att = att } end
            else
                local text = chunk_text(item)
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
    end

    local function apply_tool(update, scope)
        local id = update.toolCallId
        if not id then return end
        local key = scope and (scope .. ":" .. tostring(id)) or id
        local block = state.tools[key]
        local created = not block
        local tail = state.blocks[#state.blocks]
        if tail and tail.kind == "agent" and not tail.closed and (tail.scope == scope or not scope) then
            tail.closed = true
        end
        if not block then
            block = { kind = "tool", id = id, scope = scope }
            state.tools[key] = block
            table.insert(state.blocks, block)
        end
        for _, key in ipairs { "title", "name", "status", "rawInput", "rawOutput", "content", "locations" } do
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
        if maybe_track_background then maybe_track_background(block, created) end
        state.updated_at = os.time()
        M.schedule_render()
        notify_sidebar()
    end

    local function one_line(text, max_chars)
        if text == nil then return "" end
        text = tostring(text):gsub("%s+", " ")
        text = text:match "^%s*(.-)%s*$"
        if #text > max_chars then text = text:sub(1, max_chars - 3) .. "..." end
        return text
    end

    local function add_change_separator(change_label, previous_value, previous_label, next_value, next_label)
        if
            previous_value == nil
            or previous_value == vim.NIL
            or next_value == nil
            or next_value == vim.NIL
            or previous_value == next_value
        then
            return false
        end
        local from = one_line(previous_label or previous_value, 160)
        local to = one_line(next_label or next_value, 160)
        if from == to then
            from = tostring(previous_value)
            to = tostring(next_value)
        end
        if from == "" or to == "" then return false end
        local text = ("%s: %s to %s"):format(change_label, from, to)
        local last = state.blocks[#state.blocks]
        if last and last.kind == "separator" and last.text == text then return false end
        table.insert(state.blocks, { kind = "separator", text = text })
        state.updated_at = os.time()
        M.schedule_render()
        return true
    end

    local function add_model_separator(previous_value, previous_label, next_value, next_label)
        return add_change_separator("model", previous_value, previous_label, next_value, next_label)
    end

    local function add_effort_separator(previous_value, previous_label, next_value, next_label)
        return add_change_separator("effort", previous_value, previous_label, next_value, next_label)
    end

    local function current_turn_config()
        local model_opt = model_option()
        local effort_opt = reasoning_option()
        return {
            model_value = model_opt and model_opt.currentValue or nil,
            model_label = model_opt and option_label(model_opt) or nil,
            effort_value = effort_opt and effort_opt.currentValue or nil,
            effort_label = effort_opt and option_label(effort_opt) or nil,
        }
    end

    local function capture_turn_config_baseline()
        local cfg = current_turn_config()
        state.turn_model_value = cfg.model_value
        state.turn_model_label = cfg.model_label
        state.turn_effort_value = cfg.effort_value
        state.turn_effort_label = cfg.effort_label
    end

    local function emit_turn_config_separators()
        local cfg = current_turn_config()
        if state.turn_seq > 1 then
            if state.turn_model_value ~= nil and cfg.model_value ~= nil then
                add_model_separator(state.turn_model_value, state.turn_model_label, cfg.model_value, cfg.model_label)
            end
            if state.turn_effort_value ~= nil and cfg.effort_value ~= nil then
                add_effort_separator(state.turn_effort_value, state.turn_effort_label, cfg.effort_value, cfg.effort_label)
            end
        end
        state.turn_model_value = cfg.model_value
        state.turn_model_label = cfg.model_label
        state.turn_effort_value = cfg.effort_value
        state.turn_effort_label = cfg.effort_label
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
                    menu = one_line(hint ~= "" and hint or description, 80),
                    info = description,
                }
            end
        end
        return items
    end

    local function scalar_text(value)
        if type(value) == "string" or type(value) == "number" then return tostring(value) end
        if type(value) == "table" then
            if #value > 0 then
                local parts = {}
                for _, item in ipairs(value) do
                    local text = scalar_text(item)
                    if text then table.insert(parts, text) end
                end
                if #parts > 0 then return table.concat(parts, " ") end
            end
        end
        return nil
    end

    local function first_field(tbl, keys)
        for _, key in ipairs(keys) do
            local text = scalar_text(tbl[key])
            if text and text ~= "" then return text end
        end
        return nil
    end

    local function shell_tool_name(block)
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

    local function tool_detail(block, shell)
        local raw = type(block.rawInput) == "table" and block.rawInput or {}
        local output = type(block.rawOutput) == "table" and block.rawOutput or {}
        local meta = type(output.metadata) == "table" and output.metadata or {}
        local kind = block.tool_kind
        local name = block.name and tostring(block.name):lower() or ""
        local title = block.title and tostring(block.title):lower() or ""
        local detail
        if name == "skill" or kind == "skill" or title:match "^skill[%s:·%-]" then
            local skill_name = first_field(meta, { "name" }) or first_field(raw, { "name", "id", "skill" })
            local skill_id = first_field(raw, { "id" })
            detail = skill_name
            if detail and skill_id and skill_id ~= detail then
                detail = detail .. " (" .. skill_id .. ")"
            elseif not detail then
                detail = skill_id
            end
        elseif name == "subagent" or name == "task" or kind == "think" then
            local agent = first_field(raw, { "agent", "subagent_type", "type" })
            local desc = first_field(raw, { "description", "prompt" })
            if agent and desc then
                detail = agent .. ": " .. desc
            else
                detail = agent or desc
            end
        elseif name == "question" then
            local questions = type(raw.questions) == "table" and raw.questions or {}
            local first = type(questions[1]) == "table" and questions[1] or {}
            detail = first_field(first, { "header", "question" })
        elseif name == "todowrite" or name == "todo" then
            local todos = type(raw.todos) == "table" and raw.todos or {}
            if #todos > 0 then detail = #todos .. (#todos == 1 and " todo" or " todos") end
        elseif shell then
            detail = first_field(raw, { "command", "cmd" })
        elseif kind == "read" or kind == "edit" or kind == "write" or kind == "delete" or kind == "move" then
            detail = first_field(raw, { "filePath", "file_path", "filepath", "path" })
            if detail == nil and type(block.locations) == "table" and type(block.locations[1]) == "table" then
                detail = scalar_text(block.locations[1].path)
            end
            if not detail then
                for _, item in ipairs(type(block.content) == "table" and block.content or {}) do
                    if type(item) == "table" and item.type == "diff" and type(item.path) == "string" then
                        detail = item.path
                        break
                    end
                end
            end
            detail = display_path(detail)
        elseif kind == "search" then
            local query = first_field(raw, { "query", "pattern" })
            local path = display_path(first_field(raw, { "path" }))
            if query and path then
                detail = query .. " in " .. path
            else
                detail = query or path
            end
        elseif kind == "fetch" then
            detail = first_field(raw, { "url" })
        end
        if not detail then
            detail = first_field(raw, {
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
            detail = json_text(block.rawInput)
        end
        if type(detail) ~= "string" and type(detail) ~= "number" then return nil end
        detail = one_line(detail, 160)
        if detail == "" or detail == "{}" then return nil end
        return detail
    end

    local diff_cache = setmetatable({}, { __mode = "k" })
    local function tool_diff(content)
        if type(content) ~= "table" or content.type ~= "diff" then return nil end
        if diff_cache[content] ~= nil then return diff_cache[content] or nil end
        local path, new = content.path, content.newText
        local added = content.oldText == nil or content.oldText == vim.NIL
        local old = added and "" or content.oldText
        diff_cache[content] = false
        if type(path) ~= "string" or type(old) ~= "string" or type(new) ~= "string" then return nil end
        local entry = { plus = 0, minus = 0 }
        if added or old ~= new then
            local diff = (vim.text and vim.text.diff) or vim.diff
            local ok, hunks = pcall(diff, old, new, { result_type = "unified", ctxlen = 3 })
            if not ok then return nil end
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
        local raw = (block.name and tostring(block.name)) or (block.tool_kind and tostring(block.tool_kind)) or ""
        if raw == "" and block.title then raw = tostring(block.title) end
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

    local function strip_tool_prefix(title, label)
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

    local function truncate_cols(text, max_cols)
        if vim.api.nvim_strwidth(text) <= max_cols then return text end
        if max_cols <= 3 then return max_cols >= 3 and "..." or "" end
        local budget = max_cols - 3
        local out, width = {}, 0
        for _, ch in ipairs(vim.fn.split(text, "\\zs")) do
            local cw = vim.api.nvim_strwidth(ch)
            if width + cw > budget then break end
            out[#out + 1] = ch
            width = width + cw
        end
        return table.concat(out) .. "..."
    end

    local function tool_summary(block, max_cols, comment)
        local label = tool_label(block)
        local detail = tool_detail(block, shell_tool_name(block))
        local title = strip_tool_prefix(one_line(display_title(block.title or ""), 10000), label)
        local body = detail or ""
        if body == "" then body = title end
        if body:lower() == label:lower() then body = "" end
        local line = "[" .. label .. "]" .. (body ~= "" and (" " .. body) or "")
        if comment then line = line:gsub("%-%-", "- -") end
        local plus, minus = nil, 0
        for _, content in ipairs(type(block.content) == "table" and block.content or {}) do
            local entry = tool_diff(content)
            if entry then
                plus, minus = (plus or 0) + entry.plus, minus + entry.minus
            end
        end
        local suffix = (plus and (" +%d -%d"):format(plus, minus) or "")
            .. " ["
            .. one_line(block.status or "pending", 40)
            .. "]"
        if comment then suffix = suffix:gsub("%-%-", "- -") end
        if max_cols then
            local suffix_w = vim.api.nvim_strwidth(suffix)
            line = truncate_cols(line, math.max(4, max_cols - suffix_w))
        end
        return line .. suffix
    end

    local function tool_line(block, full)
        local max_cols = math.max(20, rule_width() - 9)
        local summary = tool_summary(block, full and nil or max_cols, true)
        return "<!-- " .. summary .. " -->"
    end

    local function tool_at_cursor() return state.tool_rows[vim.api.nvim_win_get_cursor(0)[1]] end

    maybe_track_background = function(block, created)
        local output = type(block.rawOutput) == "table" and block.rawOutput or {}
        local meta = type(output.metadata) == "table" and output.metadata or {}
        local text = ""
        for _, item in ipairs(type(block.content) == "table" and block.content or {}) do
            if type(item) == "table" then
                if item.type == "text" then
                    text = text .. tostring(item.text or "")
                elseif item.type == "content" and type(item.content) == "table" then
                    text = text .. tostring(item.content.text or "")
                end
            end
        end
        local lower = text:lower()
        local flagged = meta.background == true
            or meta.background == "true"
            or meta.backgrounded == true
            or lower:find("running in background", 1, true) ~= nil
            or lower:find("backgrounded", 1, true) ~= nil
        local shell_id = first_field(meta, { "shellID", "shellId", "shell_id", "jobID", "jobId", "job_id" })
        if block.status == "failed" and state.background_tasks[block.id] then
            state.background_tasks[block.id].status = "failed"
            notify_sidebar()
            return
        end
        if not flagged or (not shell_id and not flagged) then return end
        if block.status ~= "completed" and block.status ~= "in_progress" then return end
        if state.background_tasks[block.id] then return end
        local shell = shell_tool_name(block)
        local detail = tool_detail(block, shell)
        local title = detail or block.title or block.name or block.id
        if shell and detail and not tostring(title):lower():find(shell:lower(), 1, true) then
            title = shell .. " · " .. detail
        end
        state.background_tasks[block.id] = {
            id = block.id,
            kind = shell and "shell" or (block.tool_kind or "task"),
            title = one_line(title, 160),
            status = "running",
            started_at = vim.uv.now(),
            tool_id = block.id,
        }
        state.updated_at = os.time()
        notify_sidebar()
    end

    local function notification_body(text)
        if not text then return end
        text = text:gsub("^%s*<timestamp>[^<]*</timestamp>%s*", "", 1)
        local body, tail = text:match "^%s*<system_notification>(.-)</system_notification>(.*)$"
        if not body then return end
        tail = vim.trim(tail)
        local follow_up = "<user_query>Briefly inform the user about the task result"
            .. " and perform any follow-up actions (if needed).</user_query>"
        if tail ~= "" and tail ~= follow_up then return end
        return body
    end

    local function notification_fields(text)
        local body = notification_body(text)
        if not body then return nil end
        local task = body:match "^%s*The following task has finished%.[^<]*<task>(.-)</task>%s*$"
        local fields = {}
        for line in vim.gsplit(task or "", "\n", { plain = true }) do
            local key, value = line:match "^([%w_]+):[ \t]*(.-)%s*$"
            if key then fields[key] = value end
        end
        if
            not fields.kind
            or not fields.kind:match "^[%w_%-]+$"
            or not fields.status
            or not fields.status:match "^[%w_%-]+$"
        then
            return nil, body
        end
        return fields, body
    end

    local function mark_notified_task(text)
        local fields = notification_fields(text)
        if not fields then return end
        local title = one_line(fields.title, 160)
        for _, task in pairs(state.background_tasks) do
            if task.status == "running" then
                if
                    title == ""
                    or task.title == title
                    or task.title:find(title, 1, true)
                    or title:find(task.title, 1, true)
                then
                    task.status = fields.status == "failed" and "failed" or "completed"
                    task.finished_at = vim.uv.now()
                end
            end
        end
        notify_sidebar()
    end

    local function system_notification(block)
        if block.kind ~= "user" or block.local_prompt or #(block.attachments or {}) > 0 then return end
        local fields, body = notification_fields(block.text)
        if not body then return end
        if not fields then
            local summary = one_line(body, 180)
            return summary == "" and "System notification" or "System notification · " .. summary
        end
        local title = one_line(fields.title, 160)
        local label = ("Background %s finished (%s)"):format(fields.kind, fields.status)
        return title ~= "" and label .. " · " .. title or label
    end

    local function short_session_id(id)
        id = tostring(id or "")
        if #id > 12 then return id:sub(1, 12) .. "…" end
        return id
    end

    local function render_plan_entries(entries)
        local lines = {}
        for _, entry in ipairs(type(entries) == "table" and entries or {}) do
            local box = entry.status == "completed" and "[x]" or (entry.status == "in_progress" and "[~]" or "[ ]")
            lines[#lines + 1] = "- " .. box .. " " .. tostring(entry.content or "")
        end
        return table.concat(lines, "\n")
    end

    local function close_tail_agent(scope)
        local tail = state.blocks[#state.blocks]
        if tail and tail.kind == "agent" and not tail.closed and (scope == nil or tail.scope == scope) then
            tail.closed = true
        end
    end

    local function remove_block(block)
        for i = #state.blocks, 1, -1 do
            if state.blocks[i] == block then
                table.remove(state.blocks, i)
                break
            end
        end
        if state.plan_block == block then state.plan_block = nil end
    end

    local function ensure_compaction(id)
        state.compactions = state.compactions or {}
        local compaction = state.compactions[id]
        if not compaction then
            close_tail_agent()
            local block = { kind = "compaction", compaction_id = id, status = "in_progress", summary = "" }
            compaction = { id = id, status = "in_progress", summary_text = "", block = block }
            state.compactions[id] = compaction
            table.insert(state.blocks, block)
        end
        return compaction
    end

    local function sync_compaction(compaction)
        compaction.block.status = compaction.status
        compaction.block.summary = compaction.summary_text
        compaction.block.error = compaction.error
    end

    local function handle_orphan_update(params)
        local update = type(params) == "table" and params.update or nil
        if type(update) ~= "table" then return end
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
        elseif kind == "tool_call" or kind == "tool_call_update" then
            apply_tool(update, scope)
        elseif kind == "tool_call_content_chunk" then
            local id = update.toolCallId
            if id then
                local key = scope .. ":" .. tostring(id)
                local block = state.tools[key]
                if not block then
                    apply_tool({ toolCallId = id, content = update.content and { update.content } or {} }, scope)
                else
                    block.content = block.content or {}
                    if update.content ~= nil then table.insert(block.content, update.content) end
                    M.schedule_render()
                end
            end
        elseif kind == "plan_update" then
            local plan = type(update.plan) == "table" and update.plan or {}
            local plan_id = plan.planId or "orphan"
            state.plans = state.plans or {}
            local key = scope .. ":" .. tostring(plan_id)
            local block = state.plans[key]
            if not block then
                block = { kind = "plan", plan_id = key, text = "", scope = scope }
                state.plans[key] = block
                table.insert(state.blocks, block)
            end
            block.text = plan.type == "markdown" and tostring(plan.content or "") or render_plan_entries(plan.entries)
        elseif kind == "notice" then
            local block = {
                kind = "notice",
                severity = tostring(update.severity or "info"),
                title = one_line(update.title or "Notice", 200),
                description = update.description and one_line(update.description, 400) or "",
                scope = scope,
            }
            table.insert(state.blocks, block)
        elseif kind == "compaction_update" or kind == "compaction_summary_chunk" then
            local id = tostring(update.compactionId or "?")
            local block = { kind = "notice", severity = "info", scope = scope }
            if kind == "compaction_update" then
                block.title = "Compaction · " .. tostring(update.status or "updated")
                local summary = update.summary
                if type(summary) == "table" then
                    local parts = {}
                    for _, item in ipairs(summary) do
                        parts[#parts + 1] = chunk_text(item)
                    end
                    block.description = one_line(table.concat(parts), 400)
                elseif update.error then
                    block.description = one_line(update.error, 400)
                end
            else
                block.title = "Compaction summary"
                block.description = one_line(chunk_text(update.content), 400)
            end
            table.insert(state.blocks, block)
        else
            local summary = one_line(json_text(update), 240)
            table.insert(state.blocks, {
                kind = "notice",
                severity = "info",
                title = "Session update · " .. short_session_id(sid),
                description = (kind and tostring(kind) .. (summary ~= "" and (" · " .. summary) or "")) or summary,
                scope = scope,
            })
        end
        state.updated_at = os.time()
        M.schedule_render()
        notify_sidebar()
    end
    M._unknown_update = handle_orphan_update

    handle_update = function(params)
        local update = params and params.update
        if type(update) ~= "table" then return end
        if params.sessionId ~= state.session_id then return end
        if state.rewind_pending then return end
        local kind = update.sessionUpdate

        if kind == "user_message_chunk" then
            close_agent_blocks()
            local last = state.blocks[#state.blocks]
            local anonymous = not update.messageId or update.messageId == vim.NIL
            local new_message = anonymous
                and last
                and last.kind == "user"
                and (system_notification(last) or notification_body(message_text(update.content)))
            if
                new_message
                or not last
                or last.kind ~= "user"
                or normalize_message_id(last.message_id) ~= normalize_message_id(update.messageId)
            then
                state.plan_block = nil
            end
            local block = message_block("user", update.messageId, new_message)
            append_user_content(block, update.content)
            if anonymous then mark_notified_task(block.text) end
            state.updated_at = os.time()
            M.schedule_render()
        elseif kind == "user_message" then
            close_agent_blocks()
            state.plan_block = nil
            local block = message_block("user", update.messageId, not update.messageId or update.messageId == vim.NIL)
            block.text = ""
            block.attachments = nil
            append_user_content(block, update.content)
            mark_notified_task(block.text)
            state.updated_at = os.time()
            M.schedule_render()
        elseif kind == "agent_message_chunk" then
            touch_working()
            local block = message_block("agent", update.messageId)
            append_agent_content(block, update.content)
            state.updated_at = os.time()
            M.schedule_render()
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
            state.last_thought = chunk_text(update.content)
            state.updated_at = os.time()
            M.schedule_render()
        elseif kind == "plan" then
            touch_working()
            state.plan_block = nil
            local block = { kind = "plan", text = render_plan_entries(update.entries) }
            state.plan_block = block
            table.insert(state.blocks, block)
            M.schedule_render()
        elseif kind == "plan_update" then
            touch_working()
            local plan = type(update.plan) == "table" and update.plan or {}
            local plan_id = plan.planId
            if plan_id ~= nil then
                state.plans = state.plans or {}
                local block = state.plans[plan_id]
                if not block then
                    block = { kind = "plan", plan_id = plan_id, text = "" }
                    state.plans[plan_id] = block
                    table.insert(state.blocks, block)
                end
                if plan.type == "markdown" then
                    block.text = tostring(plan.content or "")
                else
                    block.text = render_plan_entries(plan.entries)
                end
                state.plan_block = block
                M.schedule_render()
            end
        elseif kind == "plan_removed" then
            local plan_id = update.planId or update.planId == nil and nil
            if plan_id ~= nil then
                state.plans = state.plans or {}
                local block = state.plans[plan_id]
                if block then
                    remove_block(block)
                    state.plans[plan_id] = nil
                end
            end
            M.schedule_render()
        elseif kind == "tool_call" or kind == "tool_call_update" then
            touch_working()
            apply_tool(update)
        elseif kind == "tool_call_content_chunk" then
            local id = update.toolCallId
            local block = id and state.tools[id]
            if block then
                block.content = block.content or {}
                if update.content ~= nil then table.insert(block.content, update.content) end
                maybe_track_background(block, false)
                M.schedule_render()
            end
        elseif kind == "session_info_update" then
            if update.title ~= nil then
                state.session_title = update.title == vim.NIL and nil or tostring(update.title)
            end
            state.updated_at = os.time()
            M.schedule_render()
            notify_sidebar()
        elseif kind == "available_commands_update" then
            if type(update.availableCommands) == "table" then
                state.slash_items = slash_completion_items(update.availableCommands)
            end
        elseif kind == "config_option_update" then
            if type(update.configOptions) == "table" then
                state.config_options = update.configOptions
                if state.buf and vim.api.nvim_buf_is_valid(state.buf) then sync_rule(state.buf) end
                M.schedule_render()
            end
        elseif kind == "current_mode_update" then
            -- Modes are intentionally not surfaced.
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
            if state.buf and vim.api.nvim_buf_is_valid(state.buf) then sync_rule(state.buf) end
            M.schedule_render()
            notify_sidebar()
        elseif kind == "notice" then
            close_tail_agent()
            local block = {
                kind = "notice",
                severity = tostring(update.severity or "info"),
                title = one_line(update.title or "Notice", 200),
                description = update.description and one_line(update.description, 400) or "",
            }
            table.insert(state.blocks, block)
            state.updated_at = os.time()
            M.schedule_render()
            notify_sidebar()
        elseif kind == "compaction_update" then
            local id = tostring(update.compactionId or "")
            if id ~= "" then
                local compaction = ensure_compaction(id)
                if update.status ~= nil then compaction.status = tostring(update.status) end
                if update.summary ~= nil then
                    if update.summary == vim.NIL or (type(update.summary) == "table" and #update.summary == 0) then
                        compaction.summary_text = ""
                    elseif type(update.summary) == "table" then
                        local parts = {}
                        for _, item in ipairs(update.summary) do
                            parts[#parts + 1] = chunk_text(item)
                        end
                        compaction.summary_text = table.concat(parts)
                    end
                end
                if update.error ~= nil then
                    if update.error == vim.NIL then
                        compaction.error = nil
                    else
                        compaction.error = tostring(update.error)
                    end
                end
                sync_compaction(compaction)
                state.updated_at = os.time()
                M.schedule_render()
                notify_sidebar()
            end
        elseif kind == "compaction_summary_chunk" then
            local id = tostring(update.compactionId or "")
            if id ~= "" then
                local compaction = ensure_compaction(id)
                local text = chunk_text(update.content)
                if text ~= "" then
                    compaction.summary_text = compaction.summary_text .. text
                    sync_compaction(compaction)
                    state.updated_at = os.time()
                    M.schedule_render()
                end
            end
        elseif kind == "subagent_update" then
            local child_id = update.sessionId
            if type(child_id) == "string" and child_id ~= "" and child_id ~= state.session_id then
                local child = state.children[child_id]
                if not child then
                    local ctx = {
                        connection = state.connection,
                        parent_controller = M,
                        parent_session_id = state.session_id,
                        cmd = state.cmd,
                        cwd = state.cwd,
                        root = state.root,
                        harness = state.harness or (state.agent_info and state.agent_info.name),
                        depth = (state.depth or 0) + 1,
                        open = true,
                    }
                    child = create_child_session and create_child_session(M, ctx, update) or nil
                    if child then state.children[child_id] = child end
                end
                if child and child.apply_subagent_update then child.apply_subagent_update(update) end
                state.updated_at = os.time()
                M.schedule_render()
                notify_sidebar()
            end
        elseif kind == "session_message" or kind == "session_message_chunk" then
            local message_id = normalize_message_id(update.messageId)
            if message_id ~= nil then
                state.session_messages = state.session_messages or {}
                local block = state.session_messages[message_id]
                if not block then
                    close_tail_agent()
                    block = {
                        kind = "session_message",
                        message_id = message_id,
                        sender = update.senderSessionId,
                        recipient = update.recipientSessionId,
                        text = "",
                        segments = {},
                    }
                    state.session_messages[message_id] = block
                    table.insert(state.blocks, block)
                end
                if update.senderSessionId ~= nil then
                    block.sender = update.senderSessionId == vim.NIL and nil or update.senderSessionId
                end
                if update.recipientSessionId ~= nil then
                    block.recipient = update.recipientSessionId == vim.NIL and nil or update.recipientSessionId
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
                notify_sidebar()
            end
        elseif kind == "prompt_suggestions_update" then
            state.prompt_suggestions = update.suggestions
        elseif kind == "cursor_update" then
            state.cursors = state.cursors or {}
            if update.cursorId then
                local cursor = state.cursors[update.cursorId] or {}
                if update.anchor ~= nil then cursor.anchor = update.anchor end
                if update.capabilities ~= nil then cursor.capabilities = update.capabilities end
                state.cursors[update.cursorId] = cursor
            end
        elseif kind ~= nil then
            local summary = one_line(json_text(update), 240)
            table.insert(state.blocks, {
                kind = "notice",
                severity = "info",
                title = "Session update",
                description = tostring(kind) .. (summary ~= "" and (" · " .. summary) or ""),
            })
            state.updated_at = os.time()
            M.schedule_render()
            notify_sidebar()
        end
    end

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

    local function choose_permission_option(options)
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

    local function handle_server_request(msg)
        if vim.in_fast_event() then
            vim.schedule(function() handle_server_request(msg) end)
            return
        end
        if msg.method == "mcp/message" then
            local params = type(msg.params) == "table" and msg.params or {}
            local okm, mcp = pcall(require, "acp_mcp")
            local result, err
            if not okm or type(mcp) ~= "table" or type(mcp.handle_acp_message) ~= "function" then
                err = { code = -32603, message = "MCP-over-ACP is not available" }
            else
                local called
                called, result, err = pcall(
                    mcp.handle_acp_message,
                    params.method,
                    params.params,
                    { session_id = params.sessionId }
                )
                if not called then
                    err = { code = -32603, message = tostring(result) }
                    result = nil
                end
            end
            if err then
                send_raw {
                    jsonrpc = "2.0",
                    id = msg.id,
                    result = {
                        error = {
                            code = tonumber(err.code) or -32603,
                            message = tostring(err.message or err),
                        },
                    },
                }
            else
                send_raw {
                    jsonrpc = "2.0",
                    id = msg.id,
                    result = { result = result == nil and vim.NIL or result },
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
            if type(permission_params.toolCall) == "table" then apply_tool(permission_params.toolCall) end
            local choice = choose_permission_option(permission_options)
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

    local function handle_line(line)
        local ok, msg = pcall(vim.json.decode, line)
        if not ok or type(msg) ~= "table" then return end
        local conn = state.connection
        if msg.method and msg.id ~= nil then
            local params = type(msg.params) == "table" and msg.params or {}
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
            elseif msg.method == "mcp/message" then
                if conn and conn.root_controller and conn.root_controller._mcp_notification then
                    pcall(conn.root_controller._mcp_notification, msg.params)
                end
            elseif conn and conn.root_controller and conn.root_controller._unknown_notification then
                pcall(conn.root_controller._unknown_notification, msg)
            end
        elseif msg.id ~= nil then
            local pending = conn and conn.pending or state.pending
            local callback = pending and pending[msg.id]
            if pending then pending[msg.id] = nil end
            if callback then callback(msg.error, msg.result) end
        end
    end

    local function make_reader(on_line)
        local partial = { "" }
        return function(data)
            if #data == 1 and data[1] == "" then return end
            partial[#partial] = partial[#partial] .. (data[1] or "")
            for i = 2, #data do
                partial[#partial + 1] = data[i]
            end
            while #partial > 1 do
                local line = table.remove(partial, 1)
                if line ~= "" then on_line(line) end
            end
        end
    end

    local function host_window()
        local buf = state.buf
        if not buf or not vim.api.nvim_buf_is_valid(buf) then return nil end
        local wins = vim.fn.win_findbuf(buf)
        if state.host_win and vim.api.nvim_win_is_valid(state.host_win) then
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

    update_input_decorations = function()
        local buf = state.buf
        if not buf or not vim.api.nvim_buf_is_valid(buf) then return end
        vim.api.nvim_buf_clear_namespace(buf, NS_INPUT, 0, -1)
        local start, finish = draft_range(buf)
        local placeholder = state.queue_edit and "Queued message…"
        if placeholder and finish == start + 1 and vim.api.nvim_buf_get_lines(buf, start, finish, false)[1] == "" then
            vim.api.nvim_buf_set_extmark(buf, NS_INPUT, start, 0, {
                virt_text = { { placeholder, "AcpHint" } },
                virt_text_pos = "inline",
                priority = 200,
            })
        end
    end

    local function undo_sequence(buf) return vim.api.nvim_buf_call(buf, vim.fn.undotree).seq_cur end

    local function replace_draft(lines, attachments)
        local buf = state.buf
        clear_pending_images(state.attachments)
        state.attachments = attachments or {}
        local start, finish = draft_range(buf)
        vim.bo[buf].undolevels = vim.bo[buf].undolevels
        set_lines(buf, start, finish, lines)
        mark_composer(buf, start)
        vim.bo[buf].undolevels = vim.bo[buf].undolevels
        state.undo_floor = undo_sequence(buf)
        state.render_undo = {}
        if vim.api.nvim_get_current_buf() == buf then vim.api.nvim_win_set_cursor(0, { start + 1, 0 }) end
        update_input_decorations()
        M.schedule_render()
    end

    local function clear_draft() replace_draft { "" } end

    local function draft_lines()
        local start, finish = draft_range(state.buf)
        return vim.api.nvim_buf_get_lines(state.buf, start, finish, false)
    end

    local function queued_at_cursor() return state.queue_rows[vim.api.nvim_win_get_cursor(0)[1]] end

    local function queue_index(item)
        for i, queued in ipairs(state.prompt_queue) do
            if queued == item then return i end
        end
    end

    local function edit_queued(item)
        if not queue_index(item) then return end
        if
            state.rewind_pending
            or state.edit_target
            or state.inline_edit
            or (state.queue_edit and state.queue_edit.item ~= item)
        then
            vim.notify("ACP: finish the current edit first", vim.log.levels.WARN)
            return
        end
        if not state.queue_edit then
            state.queue_edit = { item = item, lines = draft_lines(), attachments = state.attachments }
            replace_draft(vim.split(item.text, "\n", { plain = true }), vim.list_slice(item.attachments or {}))
            M.render()
        end
        focus_prompt()
    end

    local function finish_queue_edit()
        local edit = state.queue_edit
        state.queue_edit = nil
        replace_draft(edit.lines, edit.attachments)
        flush_prompts()
        M.render()
    end

    local function recall_queued(item)
        local index = queue_index(item)
        if not index then return end
        local edit = state.queue_edit
        if state.rewind_pending or state.edit_target or state.inline_edit or (edit and edit.item ~= item) then
            vim.notify("ACP: finish the current edit first", vim.log.levels.WARN)
            return
        end
        local draft = edit and edit.lines or draft_lines()
        local restored = edit and draft_lines() or vim.split(item.text, "\n", { plain = true })
        local attachments = vim.list_slice((edit and state.attachments or item.attachments) or {})
        vim.list_extend(attachments, edit and edit.attachments or state.attachments)
        if vim.deep_equal(restored, { "" }) then
            restored = draft
        elseif not vim.deep_equal(draft, { "" }) then
            restored[#restored + 1] = ""
            vim.list_extend(restored, draft)
        end
        table.remove(state.prompt_queue, index)
        state.queue_edit = nil
        replace_draft(restored, attachments)
        flush_prompts()
        M.render()
    end

    local function undo_draft()
        local buf = state.buf
        sync_editability(buf)
        local count = vim.v.count1
        local seq = undo_sequence(buf)
        while seq > state.undo_floor and count > 0 do
            local rendered = state.render_undo[seq]
            vim.cmd "silent undo"
            local previous = undo_sequence(buf)
            if previous == seq then break end
            seq = previous
            if not rendered then count = count - 1 end
        end
        M.render()
        if not draft_has_cursor(buf) then
            local start = draft_range(buf)
            vim.api.nvim_win_set_cursor(0, { start + 1, 0 })
            sync_editability(buf)
        end
    end

    local function can_undo_draft(buf)
        local seq = undo_sequence(buf)
        while state.render_undo[seq] do
            seq = state.render_undo[seq]
        end
        return seq > state.undo_floor
    end

    local function undo_inline_edit(buf)
        local edit = state.inline_edit
        if not edit then return end
        local count = vim.v.count1
        local floor = edit.undo_floor or state.undo_floor
        local seq = undo_sequence(buf)
        while seq > floor and count > 0 do
            local rendered = state.render_undo[seq]
            vim.cmd "silent undo"
            local previous = undo_sequence(buf)
            if previous == seq then break end
            seq = previous
            if not rendered then count = count - 1 end
        end
        local first, last = inline_range()
        if first and last > first then
            edit.lines = vim.api.nvim_buf_get_lines(buf, first, last, false)
            edit.nlines = #edit.lines
        elseif edit.first then
            state.rendering = true
            set_lines(buf, edit.first, edit.first, { "" })
            state.rendering = false
            edit.nlines = 1
            edit.lines = { "" }
        end
        M.render()
        first, last = inline_range()
        if first and last and last > first and vim.api.nvim_get_current_buf() == buf then
            local cur = vim.api.nvim_win_get_cursor(0)
            local row = math.max(first + 1, math.min(last, cur[1]))
            local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
            vim.api.nvim_win_set_cursor(0, { row, math.min(cur[2], #line) })
            sync_editability(buf)
        end
    end

    submit_prompt = function()
        local buf = state.buf
        if not buf or not vim.api.nvim_buf_is_valid(buf) or state.rewind_pending then return end
        local start, finish = draft_range(buf)
        local lines = vim.api.nvim_buf_get_lines(buf, start, finish, false)
        local text = table.concat(lines, "\n"):gsub("%s+$", "")
        if not text:match "%S" and #state.attachments == 0 then return end
        local attachments = state.attachments
        if state.queue_edit then
            local item = state.queue_edit.item
            item.text, item.attachments = text, attachments
            finish_queue_edit()
        elseif M.ask(text, attachments) then
            clear_draft()
        end
    end

    submit_inline_edit = function()
        local edit = state.inline_edit
        local buf = state.buf
        if not edit or not buf or not vim.api.nvim_buf_is_valid(buf) or state.rewind_pending then return end
        local first, last = inline_range()
        if not first then return end
        local lines = vim.api.nvim_buf_get_lines(buf, first, last, false)
        edit.lines = lines
        edit.nlines = #lines
        local text = table.concat(lines, "\n"):gsub("%s+$", "")
        local attachments = edit.attachments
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
        local target = edit.block
        M.rewind_from(target, function()
            state.inline_edit = nil
            M.ask(text, attachments)
        end)
    end

    cancel_inline_edit = function()
        if state.rewind_pending then return end
        if state.edit_target then
            state.edit_target = nil
            clear_draft()
            return
        end
        if not state.inline_edit then return end
        state.inline_edit = nil
        if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
            local undolevels = vim.bo[state.buf].undolevels
            vim.bo[state.buf].undolevels = -1
            M.render()
            vim.bo[state.buf].undolevels = undolevels
            state.undo_floor = undo_sequence(state.buf)
            state.render_undo = {}
        end
    end

    local function user_turn_at_cursor() return state.user_rows[vim.api.nvim_win_get_cursor(0)[1]] end

    local function last_user_turn()
        for i = #state.blocks, 1, -1 do
            local block = state.blocks[i]
            if block.kind == "user" and not system_notification(block) then return block end
        end
    end

    ensure_buffer = function()
        if state.buf and vim.api.nvim_buf_is_valid(state.buf) then return state.buf end
        local buf = vim.api.nvim_create_buf(false, true)
        vim.bo[buf].buftype = "nofile"
        vim.bo[buf].bufhidden = "hide"
        vim.bo[buf].swapfile = false
        vim.bo[buf].filetype = "markdown"
        vim.bo[buf].autocomplete = false
        local function slash_start()
            if not draft_has_cursor(buf) then return -3 end
            local col = vim.api.nvim_win_get_cursor(0)[2]
            local line = vim.api.nvim_get_current_line()
            if line:sub(col + 1, col + 1):match "%S" then return -3 end
            local before = line:sub(1, col)
            local start = before:match "^()/[^/%s]*$" or before:match "%s()/[^/%s]*$"
            return start and start - 1 or -3
        end
        vim.bo[buf].completefunc = function(findstart, base)
            if findstart == 1 then return slash_start() end
            local items = state.slash_items
            if base ~= "" then
                if vim.list_contains(vim.opt_local.completeopt:get(), "fuzzy") then
                    items = vim.fn.matchfuzzy(items, base, { key = "word", matchseq = 1 })
                else
                    items = vim.tbl_filter(function(item) return vim.startswith(item.word, base) end, items)
                end
            end
            return { words = items, refresh = "always" }
        end
        local firstName = ("acp://%d"):format(buf)
        local tokenName = ("acp://%s"):format(state.token or tostring(buf))
        local named, name_err
        for attempt = 1, 50 do
            local name = attempt == 1 and firstName
                or (attempt == 2 and tokenName or ("%s-%d"):format(tokenName, attempt - 2))
            local ok = pcall(vim.api.nvim_buf_set_name, buf, name)
            if ok then
                named = true
                break
            end
            name_err = name_err or name
        end
        if not named then vim.notify("ACP: could not name buffer near " .. tostring(name_err), vim.log.levels.WARN) end
        local opts = { buffer = buf, nowait = true, silent = true }
        local expr = vim.tbl_extend("force", opts, { expr = true })
        vim.keymap.set("i", "<C-n>", function()
            -- User completion can replace the whole slash token, including punctuation.
            local start = vim.fn.complete_info({ "mode" }).mode == "" and slash_start() >= 0
            vim.api.nvim_feedkeys(vim.keycode(start and "<C-x><C-u>" or "<C-n>"), "in", false)
        end, vim.tbl_extend("force", opts, { desc = "acp: complete slash command or advance completion" }))
        local function in_draft() return draft_has_cursor(buf) end
        local function edit_at_cursor()
            local queued = queued_at_cursor()
            if queued then
                edit_queued(queued)
                return
            end
            if M.edit_turn(user_turn_at_cursor()) and vim.fn.mode() ~= "i" then vim.cmd "startinsert" end
        end
        local function enter_inline_at_cursor()
            if state.inline_edit then return true end
            if state.read_only or state.rewind_pending then return false end
            if in_draft() or queued_at_cursor() or pending_card_under_cursor() then return false end
            local turn = user_turn_at_cursor()
            if not turn then return false end
            if not M.edit_turn(turn) then return false end
            sync_editability(buf)
            return true
        end
        M.edit_at_cursor = edit_at_cursor
        M.rewind_at_cursor = function()
            local target = user_turn_at_cursor()
            if not target and in_draft() then target = last_user_turn() end
            M.rewind_from(target)
        end
        M.cancel_edit = function()
            if state.queue_edit then
                finish_queue_edit()
                return
            end
            if state.inline_edit then
                cancel_inline_edit()
                return
            end
            if not state.edit_target or state.rewind_pending then return end
            state.edit_target = nil
            clear_draft()
        end
        vim.keymap.set("n", "<Plug>(acp-edit-turn)", edit_at_cursor, opts)
        vim.keymap.set({ "n", "i" }, "<Plug>(acp-send-inline)", submit_inline_edit, opts)
        vim.keymap.set("n", "i", function()
            sync_editability(buf)
            if in_inline_edit(buf) then return "i" end
            return (queued_at_cursor() or user_turn_at_cursor()) and "<Plug>(acp-edit-turn)" or "i"
        end, vim.tbl_extend("force", expr, { desc = "acp: edit a message or insert in draft" }))
        for _, key in ipairs { "cc", "cw", "ciw", "ce", "c$", "C", "s", "S", "a", "A", "I", "o", "O" } do
            vim.keymap.set("n", key, function()
                if not state.inline_edit then enter_inline_at_cursor() end
                vim.api.nvim_feedkeys(key, "n", false)
            end, vim.tbl_extend("force", opts, { desc = "acp: edit a message inline" }))
        end
        vim.keymap.set("n", "<Plug>(acp-recall-queued)", function() recall_queued(queued_at_cursor()) end, opts)
        vim.keymap.set("n", "<Esc>", function()
            if state.inline_edit then
                vim.schedule(function()
                    if state.inline_edit and not state.rewind_pending then cancel_inline_edit() end
                end)
                return ""
            end
            if state.queue_edit then
                vim.schedule(function()
                    if state.queue_edit then finish_queue_edit() end
                end)
                return ""
            end
            return "<Esc>"
        end, vim.tbl_extend("force", expr, { desc = "acp: cancel message edit or press Escape" }))
        vim.keymap.set(
            "n",
            "u",
            function()
                if state.rewind_pending then return end
                if in_inline_edit(buf) then
                    undo_inline_edit(buf)
                    return ""
                end
                local queued = queued_at_cursor()
                if queued then
                    recall_queued(queued)
                elseif in_draft() then
                    if state.inline_edit then
                        vim.notify("ACP: finish the current edit first (Esc or :Acp cancel-edit)", vim.log.levels.WARN)
                        return ""
                    end
                    if can_undo_draft(buf) then
                        undo_draft()
                    elseif
                        not state.queue_edit
                        and not state.edit_target
                        and not state.inline_edit
                        and vim.deep_equal(draft_lines(), { "" })
                        and #state.attachments == 0
                    then
                        local last = state.prompt_queue[#state.prompt_queue]
                        if last then
                            recall_queued(last)
                        end
                    end
                end
            end,
            vim.tbl_extend(
                "force",
                opts,
                { desc = "acp: undo a draft edit, recall a queued message, or rewind a sent prompt" }
            )
        )
        vim.keymap.set({ "n", "i" }, "<Plug>(acp-send)", submit_prompt, opts)
        vim.keymap.set("n", "<CR>", function()
            if in_inline_edit(buf) then return "<Plug>(acp-send-inline)" end
            if not in_draft() then
                local row = vim.api.nvim_win_get_cursor(0)[1]
                for _, fold in ipairs(state.tool_fold_ranges or {}) do
                    if fold.start == row then return "za" end
                end
            end
            return in_draft() and "<Plug>(acp-send)" or "<CR>"
        end, vim.tbl_extend("force", expr, { desc = "acp: send draft, toggle fold, or press Enter" }))
        vim.keymap.set("i", "<CR>", function()
            if vim.fn.pumvisible() == 1 then
                return vim.fn.complete_info({ "selected" }).selected < 0 and "<C-n><C-y>" or "<C-y>"
            end
            if in_inline_edit(buf) then return "<Plug>(acp-send-inline)" end
            return in_draft() and "<Plug>(acp-send)" or "<CR>"
        end, vim.tbl_extend("force", expr, { desc = "acp: accept completion or send draft" }))
        for _, key in ipairs { "J", "gJ" } do
            vim.keymap.set("n", key, function()
                if in_inline_edit(buf) then
                    local _, last = inline_range()
                    if last and vim.api.nvim_win_get_cursor(0)[1] == last then return "" end
                end
                return key
            end, vim.tbl_extend(
                "force",
                expr,
                { desc = "acp: avoid joining an edited message with the transcript" }
            ))
        end
        vim.keymap.set("i", "<Del>", function()
            if in_inline_edit(buf) then
                local _, last = inline_range()
                local cur = vim.api.nvim_win_get_cursor(0)
                local line = vim.api.nvim_get_current_line()
                if last and cur[1] == last and cur[2] >= #line then return "" end
            end
            return "<Del>"
        end, vim.tbl_extend(
            "force",
            expr,
            { desc = "acp: avoid joining an edited message with the transcript" }
        ))
        vim.keymap.set({ "n", "i" }, "<Plug>(acp-paste-image)", function() M.paste_image() end, opts)
        vim.keymap.set({ "n", "i" }, "<Plug>(acp-paste-clipboard)", function() M.paste_clipboard() end, opts)
        vim.keymap.set(
            { "n", "i" },
            "<C-v>",
            function() return in_draft() and "<Plug>(acp-paste-clipboard)" or "<C-v>" end,
            vim.tbl_extend("force", expr, { desc = "acp: paste clipboard text or image in draft" })
        )
        vim.keymap.set(
            "n",
            "K",
            function() M.preview_under_cursor() end,
            vim.tbl_extend("force", opts, { desc = "acp: preview diff or image" })
        )
        vim.keymap.set({ "n", "i" }, "<Plug>(acp-remove-image)", function()
            local row = pending_card_under_cursor()
            if row and remove_attachment(row.att) then M.render() end
        end, opts)
        for _, key in ipairs { "x", "dd" } do
            vim.keymap.set("n", key, function()
                if key == "dd" then
                    local queued = queued_at_cursor()
                    if queued then
                        recall_queued(queued)
                        return
                    end
                end
                local card_row = pending_card_under_cursor()
                if card_row then
                    if remove_attachment(card_row.att) then M.render() end
                    return
                end
                if not state.inline_edit then enter_inline_at_cursor() end
                vim.api.nvim_feedkeys(key, "n", false)
            end, vim.tbl_extend("force", opts, { desc = "acp: remove pending image or edit/delete" }))
        end
        vim.keymap.set({ "n", "i" }, "<C-c>", function()
            if state.prompt_in_flight then M.cancel() end
            if vim.fn.mode(1):match "^[iR]" then vim.cmd "stopinsert" end
        end, vim.tbl_extend("force", opts, { desc = "acp: interrupt turn" }))
        vim.keymap.set({ "n", "i" }, "<Plug>(acp-cycle-reasoning)", function() M.cycle_reasoning(1) end, opts)
        vim.keymap.set({ "n", "i" }, "<Plug>(acp-cycle-reasoning-prev)", function() M.cycle_reasoning(-1) end, opts)
        vim.keymap.set("n", "<Plug>(acp-pick-reasoning)", function() M.set_reasoning() end, opts)
        vim.keymap.set(
            { "n", "i" },
            "<C-t>",
            "<Plug>(acp-cycle-reasoning)",
            vim.tbl_extend("force", opts, { desc = "acp: cycle reasoning level" })
        )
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
        mark_composer(buf, 0)
        setup_buffer_events(buf)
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
        sync_editability(buf)
        if insert ~= false and vim.fn.mode() ~= "i" then vim.cmd "startinsert!" end
    end

    local function show_buffer()
        local buf = ensure_buffer()
        local wins = vim.fn.win_findbuf(buf)
        if wins[1] then
            state.host_win = wins[1]
            vim.api.nvim_set_option_value("wrap", true, { scope = "local", win = wins[1] })
            vim.api.nvim_set_option_value("number", false, { scope = "local", win = wins[1] })
            vim.api.nvim_set_option_value("relativenumber", false, { scope = "local", win = wins[1] })
            vim.api.nvim_set_option_value("foldmethod", "manual", { scope = "local", win = wins[1] })
            vim.api.nvim_set_option_value("foldenable", true, { scope = "local", win = wins[1] })
            return wins[1]
        end
        if #vim.api.nvim_list_uis() == 0 then return nil end
        local win = vim.api.nvim_get_current_win()
        vim.api.nvim_win_set_buf(win, buf)
        vim.api.nvim_set_option_value("wrap", true, { scope = "local", win = win })
        vim.api.nvim_set_option_value("number", false, { scope = "local", win = win })
        vim.api.nvim_set_option_value("relativenumber", false, { scope = "local", win = win })
        vim.api.nvim_set_option_value("foldmethod", "manual", { scope = "local", win = win })
        vim.api.nvim_set_option_value("foldenable", true, { scope = "local", win = win })
        state.host_win = win
        return win
    end

    rule_width = function()
        local win = host_window()
        if win then
            local ok, info = pcall(vim.fn.getwininfo, win)
            if ok and info and info[1] then return math.max(1, (info[1].width or 0) - (info[1].textoff or 0)) end
            return math.max(1, vim.api.nvim_win_get_width(win))
        end
        return math.max(40, vim.o.columns)
    end

    refresh_inline_images = function()
        local rows = {}
        for _, row in ipairs(state.pending_rows or {}) do
            if row.card then rows[#rows + 1] = row end
        end
        for _, row in ipairs(state.image_cards or {}) do
            rows[#rows + 1] = row
        end
        local active = {}
        for _, row in ipairs(rows) do
            active[row.att] = row
        end
        for att in pairs(state.drawn_images or {}) do
            if not active[att] then drop_pending_image(att) end
        end
        state.drawn_images = active
        if not state.buf or not vim.api.nvim_buf_is_valid(state.buf) then
            for _, row in ipairs(rows) do
                drop_pending_image(row.att)
            end
            return
        end
        local win = nil
        for _, w in ipairs(vim.fn.win_findbuf(state.buf)) do
            if
                vim.api.nvim_win_is_valid(w)
                and vim.api.nvim_win_get_tabpage(w) == vim.api.nvim_get_current_tabpage()
            then
                win = w
                break
            end
        end
        if not win then
            for _, row in ipairs(rows) do
                drop_pending_image(row.att)
            end
            return
        end
        local w0, wlast = vim.api.nvim_win_call(win, function() return vim.fn.line "w0", vim.fn.line "w$" end)
        local info = vim.fn.getwininfo(win)[1] or {}
        local avail = math.max(1, (info.width or vim.api.nvim_win_get_width(win)) - (info.textoff or 0))
        local wpos = vim.api.nvim_win_get_position(win)
        local geom = table.concat({
            win,
            info.width or 0,
            info.height or vim.api.nvim_win_get_height(win),
            info.textoff or 0,
            wpos[1] or 0,
            wpos[2] or 0,
            vim.o.columns,
            vim.o.lines,
        }, ":")
        if state.image_geometry ~= geom then
            for att in pairs(state.drawn_images or {}) do
                drop_pending_image(att)
            end
            state.drawn_images = active
            state.image_geometry = geom
        end
        local retry = false
        for _, row in ipairs(rows) do
            local att = row.att
            local sp = nil
            local ch = row.height
            local cw = row.width or 0
            local in_view = row.line >= w0 and row.line <= wlast
            if in_view then
                local pos = vim.fn.screenpos(win, row.line, 1)
                if pos and pos.row and pos.row > 0 then
                    sp = { row = pos.row, col = pos.col + (row.x or 0) + 1 }
                    ch = math.min(ch, wlast - row.line + 1)
                else
                    retry = true
                end
            end
            if not in_view then
                drop_pending_image(att)
            elseif sp and ch >= 1 and cw >= 1 then
                cw = math.min(cw, math.max(1, avail - 2))
                local key = att.thumbnail and (cw .. "x" .. ch) or ""
                if att._img_id and att._img_key ~= key then drop_pending_image(att) end
                local raw = display_raw(att, cw, ch)
                if not raw then
                    drop_pending_image(att)
                else
                    local opts = {
                        row = sp.row,
                        col = sp.col,
                        width = cw,
                        height = ch,
                        zindex = -1,
                    }
                    if att._img_id then
                        local ok = pcall(vim.ui.img.set, att._img_id, opts)
                        if not ok then drop_pending_image(att) end
                    else
                        local ok, id = pcall(vim.ui.img.set, raw, opts)
                        if ok then
                            att._img_id = id
                            att._img_key = key
                        end
                    end
                end
            end
        end
        if retry then schedule_inline_refresh() end
    end

    schedule_inline_refresh = function()
        if state.image_refresh_pending then return end
        state.image_refresh_pending = true
        vim.defer_fn(function()
            state.image_refresh_pending = false
            refresh_inline_images()
        end, 30)
    end

    local function layout_card_group(cards, max_total_w, gap)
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
        for ri, r in ipairs(rows) do
            local row_h = 0
            for _, c in ipairs(r.cards) do
                c.lines = card_lines(c.att, c.cw, c.ch)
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

    local function separator_chunks(width)
        local active = state.status == "starting"
            or state.status == "loading"
            or state.status == "ready"
            or state.status == "busy"
        local queued = active and #state.prompt_queue or 0
        local edit = state.queue_edit and "editing queued message"
            or state.inline_edit and state.inline_edit.queued_rewind and "edit queued · rewind when idle"
            or (state.inline_edit or state.edit_target) and "editing message · Esc cancel"
        local queue = queued > 0 and ("%d queued"):format(queued) or ""
        if vim.api.nvim_strwidth(queue) > width then queue = ("%dq"):format(queued) end
        if vim.api.nvim_strwidth(queue) > width then queue = "" end
        local qwidth = vim.api.nvim_strwidth(queue)

        local activity = ""
        if state.activity then
            local spinner = SPINNER[state.activity_frame % #SPINNER + 1]
            local available = queue == "" and width or width - qwidth - 3
            activity = spinner .. " " .. state.activity
            if vim.api.nvim_strwidth(activity) > available then
                activity = vim.api.nvim_strwidth(spinner) <= available and spinner or ""
            end
        end
        if queue ~= "" then activity = activity ~= "" and (activity .. " · " .. queue) or queue end

        local model = active and option_label(model_option()) or nil
        local effort_label = active and reasoning_label() or nil
        local reasoning = effort_label and effort_label ~= "" and effort_label or nil
        local right = ""
        local hint = ""
        local available = width - vim.api.nvim_strwidth(activity) - (activity ~= "" and 1 or 0)
        if edit then
            if vim.api.nvim_strwidth(edit) <= available then
                right = edit
                hint = edit
            elseif available >= 4 then
                right = "edit"
                hint = "edit"
            end
        end
        local tags = ""
        local function prepend_tag(tag)
            if tag and tag ~= "" then
                local candidate = right ~= "" and (tag .. " · " .. right) or tag
                if vim.api.nvim_strwidth(candidate) <= available then
                    right = candidate
                    tags = tags ~= "" and (tag .. " · " .. tags) or tag
                    return true
                end
            end
        end
        local both = model and model ~= "" and reasoning and reasoning ~= "" and (model .. " · " .. reasoning)
        local short_model = model and (model:match ".*/%s*(.+)$" or model)
        local short_both = short_model
            and short_model ~= model
            and reasoning
            and reasoning ~= ""
            and (short_model .. " · " .. reasoning)
        if
            not (both and prepend_tag(both))
            and not (short_both and prepend_tag(short_both))
            and not prepend_tag(model)
        then
            prepend_tag(reasoning)
        end

        local chunks = {}
        local rest = width - vim.api.nvim_strwidth(activity) - vim.api.nvim_strwidth(right)
        if activity ~= "" then
            if rest > 0 then
                activity, rest = activity .. " ", rest - 1
            end
            chunks[#chunks + 1] = { activity, "AcpActivity" }
        end
        local lead = ""
        if right ~= "" and rest > 0 then
            lead, rest = " ", rest - 1
        end
        if rest > 0 then chunks[#chunks + 1] = { string.rep("─", rest), "AcpRule" } end
        if right ~= "" then
            if tags ~= "" then
                chunks[#chunks + 1] = { lead .. tags, "AcpActivity" }
                if hint ~= "" then chunks[#chunks + 1] = { " · " .. hint, "AcpHint" } end
            else
                chunks[#chunks + 1] = { lead .. hint, "AcpHint" }
            end
        end
        return chunks
    end

    local function render_lines()
        local parts = {}
        local function add_part(key, text, cards, gap, edit_lines)
            parts[#parts + 1] = {
                key = key,
                text = text,
                cards = cards,
                gap = gap ~= false,
                edit_lines = edit_lines,
            }
        end
        local max_total_w = math.max(8, math.min(72, rule_width() - 2))
        local table_max_w = math.max(20, rule_width() - 2)
        local max_card_w, max_card_h = 5, 2
        local agent_card_w = math.max(5, math.min(28, max_total_w - 2))
        local agent_card_h = 10
        local harness = state.agent_info and state.agent_info.name
        if not harness or harness == "" then harness = state.cmd and state.cmd[1] and vim.fs.basename(state.cmd[1]) end
        local heading = "# " .. (harness and (harness .. " · ") or "") .. (state.session_id or state.status)
        if state.session_title and state.session_title ~= "" then
            heading = heading .. " · " .. tostring(state.session_title):gsub("[%c]+", " ")
        end
        add_part("heading", heading, nil, false)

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
        for _, run_block in ipairs(state.blocks) do
            if run_block.kind == "tool" then
                tool_run[#tool_run + 1] = run_block
            else
                flush_tool_run()
            end
        end
        flush_tool_run()

        local prev_tool = false
        for _, block in ipairs(state.blocks) do
            local notice = system_notification(block)
            if notice then
                add_part("notification", "<!-- " .. notice:gsub("%-%-", "- -") .. " -->")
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
                local width = math.max(1, rule_width())
                local inner = " " .. label .. " "
                local text
                if vim.api.nvim_strwidth(inner) >= width then
                    text = label
                else
                    local rest = width - vim.api.nvim_strwidth(inner)
                    local left = math.floor(rest / 2)
                    text = string.rep("─", left) .. inner .. string.rep("─", rest - left)
                end
                add_part(block, text)
                prev_tool = false
            elseif block.kind == "system" then
                local text = tostring(block.text or ""):gsub("%s+", " "):match "^%s*(.-)%s*$"
                if #text > 240 then text = text:sub(1, 237) .. "..." end
                text = text:gsub("%-%-", "- -")
                add_part(block, "<!-- " .. text .. " -->")
                prev_tool = false
            elseif block.kind == "notice" then
                local text = tostring(block.title or "Notice")
                if block.severity and block.severity ~= "" and block.severity ~= "info" then
                    text = tostring(block.severity) .. ": " .. text
                end
                if block.description and block.description ~= "" then
                    text = text .. " — " .. tostring(block.description)
                end
                text = one_line(text, 400):gsub("%-%-", "- -")
                add_part(block, "<!-- " .. text .. " -->")
                prev_tool = false
            elseif block.kind == "compaction" then
                local label = "Compaction · " .. tostring(block.status or "updated")
                if block.error and block.error ~= "" then label = label .. " · " .. tostring(block.error) end
                label = one_line(label, 300):gsub("%-%-", "- -")
                local text = "<!-- " .. label .. " -->"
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
                if tool_count_at[block] then
                    add_part({
                        kind = "tool_summary",
                        run_key = tool_count_at[block].run_key,
                        hidden = tool_count_at[block].hidden,
                    }, "<!-- " .. tool_count_at[block].text .. " -->")
                    prev_tool = true
                end
                local line = tool_line(block)
                if block.scope then
                    local scope_name = tostring(block.scope):gsub("^session:", "")
                    line = line:gsub("^<!%-%-%s*", "<!-- " .. short_session_id(scope_name) .. " · ", 1)
                end
                add_part(block, line, nil, not prev_tool)
                prev_tool = true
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

    local function sync_image_rows(buf)
        local _, finish = draft_range(buf)
        for _, row in ipairs(state.pending_rows) do
            row.top = finish + row.offset + 1
            row.line = row.top + (row.card and 1 or 0)
        end
    end

    sync_rule = function(buf)
        vim.api.nvim_buf_clear_namespace(buf, NS_RULE, 0, -1)
        local start = state.queue_start or draft_range(buf)
        if start >= vim.api.nvim_buf_line_count(buf) then return end
        vim.api.nvim_buf_set_extmark(buf, NS_RULE, start, 0, {
            virt_lines = { {}, separator_chunks(rule_width()) },
            virt_lines_above = true,
        })
    end

    local function render_transcript(buf, parts, before_write)
        local lines, user_rows, tool_rows, image_cards, separator_rows = {}, {}, {}, {}, {}
        local tool_folds = {}
        for _, part in ipairs(parts) do
            if part.gap and #lines > 0 then lines[#lines + 1] = "" end
            local start = #lines
            vim.list_extend(lines, vim.split(part.text, "\n", { plain = true }))
            if state.inline_edit and part.key == state.inline_edit.block then
                state.inline_edit.first = start
                state.inline_edit.nlines = part.edit_lines or #state.inline_edit.lines
                state.inline_edit.render_first = start
                state.inline_edit.render_count = part.edit_lines or #state.inline_edit.lines
            end
            if type(part.key) == "table" and part.key.kind == "user" then
                for row = start + 1, #lines do
                    user_rows[row] = part.key
                end
            elseif type(part.key) == "table" and part.key.kind == "tool" then
                tool_rows[start + 1] = part.key
            elseif type(part.key) == "table" and part.key.kind == "tool_summary" then
                local hidden = math.max(0, tonumber(part.key.hidden) or 0)
                tool_folds[#tool_folds + 1] = {
                    run_key = part.key.run_key,
                    start = start + 1,
                    finish = start + 1 + hidden,
                }
            elseif type(part.key) == "table" and part.key.kind == "separator" then
                for row = start + 1, #lines do
                    separator_rows[row] = true
                end
            end
            for _, card in ipairs(part.cards or {}) do
                card.top = start + card.offset + 1
                card.line = card.top + 1
                card.card = true
                image_cards[#image_cards + 1] = card
            end
        end
        local queue_start = #lines
        local queue_rows = {}
        for _, item in ipairs(state.prompt_queue) do
            local start = #lines
            if item.text ~= "" then vim.list_extend(lines, vim.split(item.text, "\n", { plain = true })) end
            for _ in ipairs(item.attachments or {}) do
                lines[#lines + 1] = "[Image]"
            end
            for row = start + 1, #lines do
                queue_rows[row] = item
            end
        end
        local start = draft_range(buf)
        local old = vim.api.nvim_buf_get_lines(buf, 0, start, false)
        local prefix, suffix = 0, 0
        while prefix < #old and old[prefix + 1] == lines[prefix + 1] do
            prefix = prefix + 1
        end
        while suffix < math.min(#old, #lines) - prefix and old[#old - suffix] == lines[#lines - suffix] do
            suffix = suffix + 1
        end
        if prefix ~= #old or prefix ~= #lines then
            before_write()
            local replacement = {}
            for i = prefix + 1, #lines - suffix do
                replacement[#replacement + 1] = lines[i]
            end
            set_lines(buf, prefix, #old - suffix, replacement)
            mark_composer(buf, #lines)
        end
        state.transcript = lines
        state.user_rows = user_rows
        state.tool_rows = tool_rows
        state.image_cards = image_cards
        state.queue_start = #state.prompt_queue > 0 and queue_start or nil
        state.queue_rows = queue_rows
        vim.api.nvim_buf_clear_namespace(buf, NS_USER, 0, -1)
        for row in pairs(user_rows) do
            vim.api.nvim_buf_set_extmark(buf, NS_USER, row - 1, 0, { line_hl_group = "AcpUser" })
        end
        vim.api.nvim_buf_clear_namespace(buf, NS_SEPARATOR, 0, -1)
        for row in pairs(separator_rows) do
            vim.api.nvim_buf_set_extmark(buf, NS_SEPARATOR, row - 1, 0, {
                end_row = row,
                end_col = 0,
                hl_group = "AcpHint",
                priority = 200,
            })
        end
        vim.api.nvim_buf_clear_namespace(buf, NS_QUEUE, 0, -1)
        for row in pairs(queue_rows) do
            vim.api.nvim_buf_set_extmark(buf, NS_QUEUE, row - 1, 0, {
                end_row = row,
                end_col = 0,
                hl_group = "AcpHint",
                priority = 200,
            })
        end
        return tool_folds
    end

    local function capture_tool_fold_state(buf)
        local wins = {}
        for _, win in ipairs(vim.fn.win_findbuf(buf)) do
            if vim.api.nvim_win_is_valid(win) then wins[#wins + 1] = win end
        end
        if #wins == 0 then return end
        local previous = state.tool_fold_ranges or {}
        if #previous == 0 then return end
        local captured = {}
        for _, win in ipairs(wins) do
            vim.api.nvim_win_call(win, function()
                local line_count = vim.api.nvim_buf_line_count(buf)
                for _, fold in ipairs(previous) do
                    if captured[fold.run_key] == nil and fold.start <= line_count then
                        if vim.fn.foldlevel(fold.start) > 0 then
                            captured[fold.run_key] = vim.fn.foldclosed(fold.start) == -1
                        end
                    end
                end
            end)
        end
        for run_key, expanded in pairs(captured) do
            state.expanded_tool_runs[run_key] = expanded
        end
    end

    local function apply_tool_folds(buf, ranges)
        local wins = {}
        for _, win in ipairs(vim.fn.win_findbuf(buf)) do
            if vim.api.nvim_win_is_valid(win) then wins[#wins + 1] = win end
        end
        if #wins == 0 then
            state.tool_fold_ranges = ranges
            return
        end
        for _, win in ipairs(wins) do
            vim.api.nvim_win_call(win, function()
                vim.api.nvim_set_option_value("foldmethod", "manual", { scope = "local", win = win })
                vim.api.nvim_set_option_value("foldenable", true, { scope = "local", win = win })
                vim.cmd "silent! normal! zE"
                local line_count = vim.api.nvim_buf_line_count(buf)
                for _, fold in ipairs(ranges) do
                    local start = fold.start
                    local finish = math.min(fold.finish, line_count)
                    if start >= 1 and finish > start then
                        vim.cmd(("silent! %d,%dfold"):format(start, finish))
                        if state.expanded_tool_runs[fold.run_key] then
                            vim.cmd(("silent! %dfoldopen"):format(start))
                        else
                            vim.cmd(("silent! %dfoldclose"):format(start))
                        end
                    end
                end
            end)
        end
        state.tool_fold_ranges = ranges
    end

    function M.render()
        local buf = ensure_buffer()
        state.rendering = true
        if state.inline_edit and state.inline_edit.first then
            if (state.inline_edit.nlines or 0) < 1 then
                state.inline_edit.lines = { "" }
                state.inline_edit.nlines = 1
            else
                local first, last = inline_range()
                if first and last > first then
                    state.inline_edit.lines = vim.api.nvim_buf_get_lines(buf, first, last, false)
                    state.inline_edit.nlines = #state.inline_edit.lines
                end
            end
        end
        local parts, pending_lines, pending_entries = render_lines()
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
        capture_tool_fold_state(buf)
        local tool_folds = render_transcript(buf, parts, before_write)
        apply_tool_folds(buf, tool_folds)
        local _, finish = draft_range(buf)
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
        if before_seq then
            vim.bo[buf].undolevels = vim.bo[buf].undolevels
            local seq = undo_sequence(buf)
            if seq ~= before_seq then state.render_undo[seq] = before_seq end
        end
        sync_image_rows(buf)
        sync_rule(buf)
        sync_editability(buf)
        update_input_decorations()
        refresh_inline_images()
        schedule_inline_refresh()
        state.rendering = false
    end

    function M.schedule_render()
        if state.render_pending then return end
        state.render_pending = true
        vim.defer_fn(function()
            state.render_pending = false
            if not state.buf or vim.api.nvim_buf_is_valid(state.buf) then M.render() end
        end, 30)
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
                state.status = "dead"
                state.loading = false
                set_activity(nil)
                state.prompt_in_flight = false
                state.rewind_pending = nil
                M.schedule_render()
                notify_sidebar()
            end,
        }
        conn.views[id] = view
        state.view = view
        local queued = conn.pending_updates and conn.pending_updates[id]
        if queued then
            conn.pending_updates[id] = nil
            for _, params in ipairs(queued) do
                handle_update(params)
            end
        end
        notify_sidebar()
    end

    unregister_view = function(id)
        local conn = state.connection
        if not conn or not id or not conn.views then return end
        local view = conn.views[id]
        if view and view.controller == M then conn.views[id] = nil end
    end

    M.apply_subagent_update = function(update)
        if type(update) ~= "table" then return end
        if update.title ~= nil then
            state.session_title = update.title == vim.NIL and nil or tostring(update.title)
            if state.read_only then state.name = state.session_title end
        end
        if update.description ~= nil then
            state.subagent_description = update.description == vim.NIL and nil or tostring(update.description)
        end
        if update.capabilities ~= nil then
            state.subagent_capabilities = update.capabilities == vim.NIL and nil or update.capabilities
        end
        if type(update.cwd) == "string" and update.cwd ~= "" then set_cwd(update.cwd) end
        if update.state ~= nil then
            local snapshot = update.state
            if snapshot == vim.NIL then
                state.subagent_state = nil
                state.subagent_stop_reason = nil
                if state.read_only and state.status ~= "dead" then
                    state.status = "ready"
                    set_activity(nil)
                end
            elseif type(snapshot) == "table" then
                local name = tostring(snapshot.state or "")
                state.subagent_state = name
                state.subagent_stop_reason = snapshot.stopReason
                if type(snapshot.usage) == "table" then state.subagent_usage = snapshot.usage end
                if name == "running" then
                    state.status = "busy"
                    set_activity "working"
                elseif name == "idle" then
                    state.status = "ready"
                    set_activity(nil)
                elseif name == "requires_action" then
                    state.status = "requires_action"
                    set_activity(nil)
                elseif name == "unknown" then
                    state.status = "unknown"
                    set_activity(nil)
                else
                    state.status = "ready"
                    set_activity(nil)
                end
            end
        end
        state.updated_at = os.time()
        M.schedule_render()
        notify_sidebar()
    end

    function M._attach_child(ctx, info)
        if not ctx or not ctx.connection or type(info) ~= "table" then return false end
        if type(info.sessionId) ~= "string" or info.sessionId == "" then return false end
        state.connection = ctx.connection
        state.read_only = true
        state.parent_session_id = ctx.parent_session_id
        state.parent_controller = ctx.parent_controller
        state.depth = ctx.depth or 1
        state.cmd = ctx.cmd
        state.harness = ctx.harness
        state.status = "ready"
        state.loading = false
        state.session_id = info.sessionId
        state.session_title = type(info.title) == "string" and info.title or nil
        state.name = state.session_title
        state.subagent_description = type(info.description) == "string" and info.description or nil
        state.subagent_capabilities = type(info.capabilities) == "table" and info.capabilities or nil
        state.blocks = {}
        state.tools = {}
        state.plan_block = nil
        state.pending = {}
        state.next_id = 0
        state.prompt_queue = {}
        state.queue_rows = {}
        state.queue_start = nil
        state.queue_edit = nil
        state.edit_target = nil
        state.inline_edit = nil
        state.rewind_pending = nil
        state.prompt_in_flight = false
        state.attachments = {}
        state.pending_rows = {}
        state.image_cards = {}
        state.drawn_images = {}
        state.transcript = {}
        state.user_rows = {}
        state.tool_rows = {}
        state.tool_fold_ranges = {}
        state.expanded_tool_runs = {}
        state.undo_floor = 0
        state.render_undo = {}
        state.background_tasks = {}
        state.compactions = {}
        state.plans = nil
        state.session_messages = nil
        state.usage = nil
        state.updated_at = os.time()
        state.started_at = os.time()
        if type(info.cwd) == "string" and info.cwd ~= "" then
            set_cwd(info.cwd)
        else
            set_cwd(ctx.cwd)
        end
        register_view(info.sessionId)
        M.apply_subagent_update(info)
        if ctx.open ~= false and #vim.api.nvim_list_uis() > 0 then
            M.open_split { focus = false }
        else
            ensure_buffer()
            M.render()
        end
        notify_sidebar()
        return true
    end

    function M.open_split(opts)
        opts = opts or {}
        local buf = ensure_buffer()
        local wins = vim.fn.win_findbuf(buf)
        for _, win in ipairs(wins) do
            if vim.api.nvim_win_is_valid(win) then
                state.host_win = win
                state.preferred_win = win
                if opts.focus then vim.api.nvim_set_current_win(win) end
                return win
            end
        end
        if #vim.api.nvim_list_uis() == 0 then return nil end
        local anchor = opts.win and vim.api.nvim_win_is_valid(opts.win) and opts.win or fallback_main_window()
        local tab = anchor and vim.api.nvim_win_get_tabpage(anchor) or 0
        local target = rightmost_normal_window(tab)
        if not target or target == 0 then target = anchor or vim.api.nvim_get_current_win() end
        local enter = opts.focus == true
        local ok, win = pcall(vim.api.nvim_open_win, buf, enter, {
            split = opts.direction or "right",
            win = target,
        })
        if not ok or not win then
            if enter then
                pcall(vim.cmd, "vsplit")
            else
                pcall(vim.cmd, "botright vsplit")
            end
            win = vim.api.nvim_get_current_win()
            vim.api.nvim_win_set_buf(win, buf)
        end
        vim.api.nvim_set_option_value("wrap", true, { scope = "local", win = win })
        vim.api.nvim_set_option_value("number", false, { scope = "local", win = win })
        vim.api.nvim_set_option_value("relativenumber", false, { scope = "local", win = win })
        vim.api.nvim_set_option_value("foldmethod", "manual", { scope = "local", win = win })
        vim.api.nvim_set_option_value("foldenable", true, { scope = "local", win = win })
        state.host_win = win
        state.preferred_win = win
        M.render()
        if enter and not state.read_only then focus_prompt(false) end
        return win
    end

    close_preview = function()
        local p = state.preview
        if not p then return end
        state.preview = nil
        if p.img_id then pcall(vim.ui.img.del, p.img_id) end
        local cur = vim.api.nvim_get_current_win()
        if p.win and vim.api.nvim_win_is_valid(p.win) then pcall(vim.api.nvim_win_close, p.win, true) end
        if p.buf and vim.api.nvim_buf_is_valid(p.buf) then pcall(vim.api.nvim_buf_delete, p.buf, { force = true }) end
        if cur == p.win and p.source_win and vim.api.nvim_win_is_valid(p.source_win) then
            pcall(vim.api.nvim_set_current_win, p.source_win)
        end
    end

    local function open_preview(lines, opts)
        opts = opts or {}
        if #lines == 0 then lines = { "" } end
        local src_win = vim.api.nvim_get_current_win()
        local buf, win = vim.lsp.util.open_floating_preview(lines, opts.filetype, {
            wrap = opts.wrap == true,
        })
        if not buf or not win then return false end
        vim.api.nvim_set_option_value("winhighlight", "Normal:NormalFloat", { scope = "local", win = win })
        state.preview = { win = win, buf = buf, source_win = src_win }
        local popts = { buffer = buf, nowait = true, silent = true }
        vim.keymap.set("n", "q", function() close_preview() end, popts)
        vim.keymap.set("n", "<Esc>", function() close_preview() end, popts)
        vim.keymap.set("n", "K", function() close_preview() end, popts)
        return true
    end

    local function tool_hover_lines(block, body_lines)
        local header = tool_summary(block, nil)
        if block.scope then
            header = short_session_id(tostring(block.scope):gsub("^session:", "")) .. " · " .. header
        end
        local lines = { header, "" }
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
                            parts[#parts + 1] = chunk_text(inner)
                        end
                    elseif type(inner) == "string" then
                        parts[#parts + 1] = inner
                    end
                elseif item.type == "resource" and type(item.resource) == "table" then
                    parts[#parts + 1] = tostring(item.resource.text or item.resource.uri or "")
                elseif item.type == "resource_link" then
                    parts[#parts + 1] = tostring(item.name or item.uri or "[resource]")
                elseif item.type == "terminal" then
                    parts[#parts + 1] = "[terminal " .. tostring(item.terminalId or "") .. "]"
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
                local text = scalar_text(value)
                if not text then text = json_text(value) end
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
            if next(rest) then add_labeled("output", json_text(rest)) end
        end
        if #lines == 0 then
            local detail = tool_detail(block, shell_tool_name(block)) or block.title or block.name
            local status = tostring(block.status or "pending")
            lines[#lines + 1] = "No output yet (" .. status .. ")"
            if detail and detail ~= "" then lines[#lines + 1] = detail end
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
        })
    end

    function M.preview_under_cursor()
        if state.preview then
            local preview = state.preview
            if preview.win and vim.api.nvim_win_is_valid(preview.win) then
                vim.api.nvim_set_current_win(preview.win)
                return true
            end
            close_preview()
            return true
        end
        if not state.buf or vim.api.nvim_get_current_buf() ~= state.buf then return false end
        local block = tool_at_cursor()
        if block then
            if preview_diff(block) then return true end
            if preview_tool_result(block) then return true end
        end
        sync_image_rows(state.buf)
        local row = pending_card_under_cursor() or card_row_under_cursor(state.image_cards)
        if not row then return false end
        local att = row.att
        if att.mime ~= "image/png" then
            add_system("image preview supports PNG only (" .. tostring(att.mime) .. ")")
            return false
        end
        if state.img_supported == nil then
            local ok, supported = pcall(vim.ui.img._supported, { timeout = 500 })
            state.img_supported = ok and supported or false
        end
        if not state.img_supported then
            add_system "terminal does not support image preview"
            return false
        end
        local raw = att.raw or vim.base64.decode(att.data)
        local w, h = png_dimensions(raw)
        if not w or not h then
            add_system "image preview: invalid PNG"
            return false
        end
        local max_w, max_h = 60, 16
        local cw, ch
        if max_h * 2 * (w / h) > max_w then
            cw = max_w
            ch = math.max(1, math.floor(cw * (h / w) / 2 + 0.5))
        else
            ch = max_h
            cw = math.max(1, math.floor(ch * 2 * (w / h) + 0.5))
        end
        ch = math.max(1, math.min(ch, max_h))
        local buf = vim.api.nvim_create_buf(false, true)
        vim.bo[buf].buftype = "nofile"
        vim.bo[buf].bufhidden = "wipe"
        vim.bo[buf].swapfile = false
        local rows = {}
        for i = 1, ch do
            rows[i] = ""
        end
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, rows)
        local total_w, total_h = cw + 2, ch + 2
        local src_win = vim.api.nvim_get_current_win()
        local wpos = vim.api.nvim_win_get_position(src_win)
        local cursor_row0 = wpos[1] + vim.fn.winline() - 1
        local cursor_col0 = wpos[2] + vim.fn.wincol() - 1
        local row = cursor_row0 - total_h
        if row < 0 then row = cursor_row0 + 1 end
        row = math.max(0, math.min(row, math.max(0, vim.o.lines - total_h)))
        local col = math.max(0, math.min(cursor_col0, math.max(0, vim.o.columns - total_w)))
        local win = vim.api.nvim_open_win(buf, false, {
            relative = "editor",
            row = row,
            col = col,
            width = cw,
            height = ch,
            border = "single",
            title = " image ",
            style = "minimal",
            zindex = 60,
        })
        local sp = vim.fn.screenpos(win, 1, 1)
        local img_row, img_col
        if sp and sp.row and sp.row > 0 then
            img_row, img_col = sp.row, sp.col
        else
            img_row, img_col = row + 2, col + 2
        end
        local ok, img_id = pcall(vim.ui.img.set, raw, {
            row = img_row,
            col = img_col,
            width = cw,
            height = ch,
            zindex = 50,
        })
        if not ok then
            pcall(vim.api.nvim_win_close, win, true)
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
            add_system("image preview failed: " .. tostring(img_id))
            return false
        end
        state.preview = {
            win = win,
            buf = buf,
            img_id = img_id,
            source_win = src_win,
        }
        local popts = { buffer = buf, nowait = true, silent = true }
        vim.keymap.set("n", "q", function() close_preview() end, popts)
        vim.keymap.set("n", "<Esc>", function() close_preview() end, popts)
        vim.keymap.set("n", "K", function() close_preview() end, popts)
        return true
    end

    local function execute_queued_rewind()
        local edit = state.inline_edit
        if not edit or not edit.queued_rewind or state.rewind_pending then return false end
        if state.prompt_in_flight or state.status ~= "ready" or #state.prompt_queue > 0 then return false end
        if state.queue_edit then return false end
        submit_inline_edit()
        return state.rewind_pending ~= nil
    end

    flush_prompts = function()
        if state.status ~= "ready" or state.prompt_in_flight then return end
        if execute_queued_rewind() then return end
        if #state.prompt_queue == 0 then return end
        if state.queue_edit and state.queue_edit.item == state.prompt_queue[1] then return end
        local item = table.remove(state.prompt_queue, 1)
        local text = type(item) == "table" and item.text or item
        local attachments = type(item) == "table" and item.attachments or nil
        state.prompt_in_flight = true
        state.status = "busy"
        state.turn_seq = state.turn_seq + 1
        state.tools = {}
        state.plan_block = nil
        set_activity "thinking"
        emit_turn_config_separators()
        table.insert(state.blocks, { kind = "user", text = text, attachments = attachments, local_prompt = true })
        M.schedule_render()
        local prompt = {}
        if text ~= "" then table.insert(prompt, { type = "text", text = text }) end
        for _, att in ipairs(attachments or {}) do
            table.insert(prompt, { type = "image", mimeType = att.mime, data = att.data })
        end
        request("session/prompt", {
            sessionId = state.session_id,
            prompt = prompt,
        }, function(err, result)
            state.prompt_in_flight = false
            local tail = state.blocks[#state.blocks]
            if tail and tail.kind == "agent" then tail.closed = true end
            state.status = "ready"
            set_activity(nil)
            if err then
                add_system("prompt error: " .. json_text(err))
            elseif result and result.stopReason and result.stopReason ~= "end_turn" then
                add_system("turn ended: " .. tostring(result.stopReason))
            end
            M.schedule_render()
            flush_prompts()
        end)
    end

    local function session_system_prompt(agent_caps)
        agent_caps = agent_caps or state.agent_capabilities or {}
        local session_caps = type(agent_caps.sessionCapabilities) == "table" and agent_caps.sessionCapabilities or {}
        if session_caps.systemPrompt == nil or session_caps.systemPrompt == vim.NIL then return nil end
        local parts = {
            "When delegating work to subagents, use the nvim_agent_ui MCP tools",
            "(launch_agent_ui, list_harnesses, send_agent, ask_agent, wait_agent, read_agent, list_agents, stop_agent)",
            "instead of built-in subagent or task tools. Workers run as native ACP",
            "sessions in Neovim splits.",
        }
        if state.name then
            parts[#parts + 1] = "Your agent name is " .. tostring(state.name) .. "."
        end
        if state.parent_address then
            parts[#parts + 1] = "Your caller address is " .. tostring(state.parent_address)
                .. "; use send_agent or ask_agent to reply to it."
        end
        parts[#parts + 1] = "Use send_agent/ask_agent to message other agents by name or session id."
        return {
            mode = "append",
            content = { { type = "text", text = table.concat(parts, " ") } },
        }
    end

    local function session_mcp_servers(agent_caps)
        local ok, mcp = pcall(require, "acp_mcp")
        if not ok or type(mcp) ~= "table" then return {} end
        agent_caps = agent_caps or state.agent_capabilities or {}
        local capabilities = type(agent_caps.mcpCapabilities) == "table" and agent_caps.mcpCapabilities or {}
        if capabilities.acp == true then
            return {
                {
                    type = "acp",
                    name = "nvim_agent_ui",
                    serverId = mcp.server_id or "nvim-agent-ui",
                },
            }
        end
        if capabilities.http == true and type(mcp.ensure_http) == "function" then
            local url = type(mcp.http_url_for) == "function" and mcp.http_url_for(state.token) or mcp.ensure_http()
            if url then
                return {
                    {
                        type = "http",
                        name = "nvim_agent_ui",
                        url = url,
                        headers = {},
                    },
                }
            end
        end
        if type(mcp.stdio_server) == "function" and vim.v.servername ~= "" then
            local server = mcp.stdio_server(state.token)
            if server then return { server } end
        end
        return {}
    end

    local function apply_start_config(opts, done)
        local pending = {}
        local session_id = state.session_id
        if type(opts.model) == "string" and opts.model ~= "" then
            local opt = model_option()
            if opt then
                local item = resolve_option_choice(opt, opts.model)
                if item then
                    pending[#pending + 1] = {
                        id = option_id(opt),
                        value = item.value,
                        label = "model",
                    }
                else
                    add_system("model not available: " .. opts.model)
                end
            else
                add_system "agent does not advertise a model option"
            end
        end
        if type(opts.effort) == "string" and opts.effort ~= "" then
            local opt = reasoning_option()
            if opt then
                local item = resolve_option_choice(opt, opts.effort)
                if item then
                    pending[#pending + 1] = {
                        id = option_id(opt),
                        value = item.value,
                        label = "effort",
                    }
                else
                    add_system("effort not available: " .. opts.effort)
                end
            else
                add_system "agent does not advertise an effort option"
            end
        end
        local index = 0
        local function next_step()
            index = index + 1
            local item = pending[index]
            if not item then
                done()
                return
            end
            local params = {
                sessionId = session_id,
                configId = item.id,
                value = item.value,
            }
            if type(item.value) == "boolean" then params.type = "boolean" end
            request("session/set_config_option", params, function(err, result)
                if state.session_id ~= session_id then return end
                if err then
                    add_system(("set %s error: %s"):format(item.label, json_text(err)))
                elseif type(result) == "table" and type(result.configOptions) == "table" then
                    state.config_options = result.configOptions
                end
                next_step()
            end)
        end
        next_step()
    end

    local function can_rewind(target)
        if not target then
            vim.notify("ACP: place the cursor on a sent message", vim.log.levels.WARN)
        elseif not rewind.supported(state.cmd, state.agent_capabilities) then
            vim.notify("ACP: the connected agent does not support history rewrites", vim.log.levels.WARN)
        elseif state.rewind_pending then
            vim.notify("ACP: a rewind is already in progress", vim.log.levels.WARN)
        else
            return true
        end
        return false
    end

    function M.edit_turn(target)
        if state.read_only then
            vim.notify("ACP: subagent sessions are read-only", vim.log.levels.WARN)
            return false
        end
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
        if state.queue_edit or state.edit_target then
            vim.notify("ACP: finish the current edit first", vim.log.levels.WARN)
            return false
        end
        local lines = vim.split(target.text or "", "\n", { plain = true })
        if #lines == 0 then lines = { "" } end
        local attachments = {}
        for _, att in ipairs(target.attachments or {}) do
            local copy = vim.tbl_extend("force", {}, att)
            copy._img_id = nil
            attachments[#attachments + 1] = copy
        end
        state.inline_edit = {
            block = target,
            lines = lines,
            nlines = #lines,
            attachments = attachments,
            original = target.text or "",
            undo_floor = undo_sequence(state.buf),
        }
        M.render()
        state.undo_floor = undo_sequence(state.buf)
        state.render_undo = {}
        state.inline_edit.undo_floor = state.undo_floor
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
        if state.inline_edit and not on_success then
            state.inline_edit = nil
            M.render()
        end
        if state.edit_target and not on_success then
            vim.notify("ACP: finish the current edit first (Esc or :Acp cancel-edit)", vim.log.levels.WARN)
            return
        end
        if state.status ~= "ready" or state.prompt_in_flight or #state.prompt_queue > 0 then
            vim.notify("ACP: wait for the current turn and queue to finish before rewinding", vim.log.levels.WARN)
            return
        end
        local prompts, position, ordinal = {}, nil, nil
        for i, block in ipairs(state.blocks) do
            if block.kind == "user" and not system_notification(block) then
                prompts[#prompts + 1] = block.text
                if block == target then
                    position, ordinal = i, #prompts
                end
            end
        end
        if not position then return end
        local token = {}
        state.rewind_pending = token
        if vim.api.nvim_get_mode().mode:match "^[iR]" then vim.cmd "stopinsert" end
        sync_editability(state.buf)
        set_activity "rewinding"
        local finished = false
        local finish
        local timer = vim.uv.new_timer()
        token.timer = timer
        timer:start(
            90000,
            0,
            vim.schedule_wrap(function()
                if state.rewind_pending ~= token then return end
                finish "rewind timed out"
            end)
        )
        finish = function(err)
            if finished then return end
            finished = true
            if token.timer then
                pcall(token.timer.stop, token.timer)
                pcall(token.timer.close, token.timer)
                token.timer = nil
            end
            if state.rewind_pending == token then state.rewind_pending = nil end
            set_activity(nil)
            sync_editability(state.buf)
            if err then vim.notify("ACP: " .. err, vim.log.levels.WARN) end
        end
        rewind.rewrite(state.cmd, state.cwd, state.session_id, prompts, ordinal, function(info, err)
            if state.rewind_pending ~= token or not vim.api.nvim_buf_is_valid(state.buf) then return end
            if not info then
                finish(err)
                return
            end
            for i = #state.blocks, position, -1 do
                state.blocks[i] = nil
            end
            state.plan_block = nil
            state.tools = {}
            state.edit_target = nil
            state.inline_edit = nil
            finish()
            local undolevels = vim.bo[state.buf].undolevels
            vim.bo[state.buf].undolevels = -1
            if on_success then on_success() end
            M.render()
            vim.bo[state.buf].undolevels = undolevels
            state.undo_floor = undo_sequence(state.buf)
            state.render_undo = {}
        end)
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
        return #state.blocks == 0
            and not state.prompt_in_flight
            and #state.prompt_queue == 0
            and not state.loading
            and not state.rewind_pending
    end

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
                if on_done then on_done(nil, "session/list error: " .. json_text(err)) end
                return
            end
            local raw = type(result) == "table" and type(result.sessions) == "table" and result.sessions or {}
            local items = {}
            for _, item in ipairs(raw) do
                local meta = type(item) == "table" and type(item._meta) == "table" and item._meta or nil
                if
                    type(item) == "table"
                    and type(item.sessionId) == "string"
                    and not (meta and meta["opencode/child-session"])
                then
                    items[#items + 1] = item
                end
            end
            if on_sessions then on_sessions(items) end
            if on_done then on_done(items) end
        end)
        return true
    end

    function M.attach_session(target, opts)
        opts = opts or {}
        if state.read_only then return false end
        if not transport_job() then
            vim.notify("ACP: no active agent", vim.log.levels.WARN)
            return false
        end
        if state.prompt_in_flight or #state.prompt_queue > 0 or state.rewind_pending or state.loading then
            vim.notify("ACP: wait for the current turn to finish before resuming", vim.log.levels.WARN)
            return false
        end
        local id = type(target) == "table" and target.sessionId or target
        if type(id) ~= "string" or id == "" then return false end
        local caps = state.agent_capabilities or {}
        local sc = type(caps.sessionCapabilities) == "table" and caps.sessionCapabilities or {}
        local method = caps.loadSession and "session/load" or (type(sc.resume) == "table" and "session/resume" or nil)
        if not method then
            state.status = "error"
            add_system "agent does not support resuming sessions"
            vim.notify("ACP: agent does not support resuming sessions", vim.log.levels.WARN)
            return false
        end

        clear_all_images()
        state.blocks = {}
        state.tools = {}
        state.plan_block = nil
        state.config_options = {}
        state.slash_items = {}
        state.config_seq = 0
        state.attachments = {}
        state.pending_rows = {}
        state.image_cards = {}
        state.drawn_images = {}
        state.transcript = {}
        state.user_rows = {}
        state.tool_rows = {}
        state.tool_fold_ranges = {}
        state.expanded_tool_runs = {}
        state.edit_target = nil
        state.inline_edit = nil
        state.queue_rows = {}
        state.queue_start = nil
        state.queue_edit = nil
        state.children = {}
        state.background_tasks = {}
        state.compactions = {}
        state.plans = nil
        state.session_messages = nil
        state.usage = nil
        state.turn_model_value = nil
        state.turn_model_label = nil
        state.turn_effort_value = nil
        state.turn_effort_label = nil
        state.turn_seq = 0
        state.parent_address = nil
        state.session_id = id
        state.session_title = type(target) == "table" and type(target.title) == "string" and target.title or nil
        if type(target) == "table" and type(target.cwd) == "string" and target.cwd ~= "" then set_cwd(target.cwd) end
        if not state.custom_mcp then state.mcp_servers = session_mcp_servers(state.agent_capabilities) end
        if register_view then register_view(id) end
        if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
            set_lines(state.buf, 0, -1, { "" })
            state.composer_mark = nil
            state.card_mark = nil
            for _, ns in ipairs { NS_RULE, NS_INPUT, NS_REGION, NS_QUEUE, NS_USER } do
                vim.api.nvim_buf_clear_namespace(state.buf, ns, 0, -1)
            end
            mark_composer(state.buf, 0)
            state.undo_floor = undo_sequence(state.buf)
            state.render_undo = {}
        end
        state.status = "loading"
        state.loading = true
        set_activity "loading"
        M.schedule_render()

        request(method, {
            sessionId = id,
            cwd = state.cwd,
            mcpServers = state.mcp_servers,
            systemPrompt = session_system_prompt(),
        }, function(err, result)
            if state.session_id ~= id then return end
            state.loading = false
            set_activity(nil)
            if err then
                state.status = "error"
                if unregister_view then unregister_view(id) end
                state.session_id = nil
                add_system(method .. " error: " .. json_text(err))
                M.schedule_render()
                return
            end
            result = type(result) == "table" and result or {}
            if type(result.configOptions) == "table" then state.config_options = result.configOptions end
            if type(result.availableCommands) == "table" then
                state.slash_items = slash_completion_items(result.availableCommands)
            end
            state.status = "ready"
            capture_turn_config_baseline()
            if method == "session/resume" and #state.blocks == 0 then
                add_system "resumed session (agent does not replay history)"
            end
            local buf = ensure_buffer()
            local undolevels = vim.bo[buf].undolevels
            vim.bo[buf].undolevels = -1
            M.render()
            vim.bo[buf].undolevels = undolevels
            state.undo_floor = undo_sequence(buf)
            state.render_undo = {}
            if opts.focus then focus_prompt(false) end
            flush_prompts()
        end)
        return true
    end

    function M.start(opts)
        opts = opts or {}
        if state.job then return true end
        local cmd = opts.cmd or vim.g.acp_cmd
        if not cmd and opts.harness then cmd = harness_command(opts.harness) end
        if type(cmd) == "string" then cmd = vim.fn.split(cmd) end
        if type(cmd) ~= "table" or #cmd == 0 then
            state.status = "error"
            local msg = "no ACP harness selected; use :Acp"
            if opts.on_error then
                opts.on_error(msg)
            else
                vim.notify("ACP: " .. msg, vim.log.levels.WARN)
            end
            return false
        end
        state.cmd = cmd
        state.name = opts.name or state.name
        state.harness = opts.harness or state.harness
        state.parent_address = opts.parent_address
        state.connection = nil
        state.read_only = false
        state.parent_session_id = nil
        state.depth = 0
        state.children = {}
        state.usage = nil
        state.background_tasks = {}
        state.compactions = {}
        state.plans = nil
        state.session_messages = nil
        state.subagent_state = nil
        state.subagent_capabilities = nil
        state.subagent_description = nil
        state.parent_controller = nil
        state.turn_model_value = nil
        state.turn_model_label = nil
        state.turn_effort_value = nil
        state.turn_effort_label = nil
        set_cwd(opts.cwd)
        state.status = "starting"
        state.loading = false
        set_activity(nil)
        state.turn_seq = 0
        state.plan_block = nil
        state.session_id = nil
        state.session_title = nil
        state.agent_info = nil
        state.agent_capabilities = nil
        clear_all_images()
        state.config_options = {}
        state.slash_items = {}
        state.config_seq = 0
        state.attachments = {}
        state.pending_rows = {}
        state.image_cards = {}
        state.drawn_images = {}
        state.transcript = {}
        state.user_rows = {}
        state.tool_rows = {}
        state.tool_fold_ranges = {}
        state.expanded_tool_runs = {}
        state.edit_target = nil
        state.inline_edit = nil
        state.rewind_pending = nil
        state.blocks = {}
        state.tools = {}
        state.pending = {}
        state.next_id = 0
        state.prompt_queue = {}
        state.queue_rows = {}
        state.queue_start = nil
        state.queue_edit = nil
        state.undo_floor = 0
        state.render_undo = {}
        state.prompt_in_flight = false
        state.stderr = {}
        state.updated_at = os.time()
        state.started_at = os.time()

        if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
            set_lines(state.buf, 0, -1, { "" })
            state.composer_mark = nil
            state.card_mark = nil
            for _, ns in ipairs { NS_RULE, NS_INPUT, NS_REGION, NS_QUEUE, NS_USER } do
                vim.api.nvim_buf_clear_namespace(state.buf, ns, 0, -1)
            end
            mark_composer(state.buf, 0)
            state.undo_floor = undo_sequence(state.buf)
        end
        if opts.show ~= false then
            if show_buffer() then
                M.render()
                if opts.focus then focus_prompt(false) end
            end
        end
        if not opts.on_init then M.schedule_render() end

        state.custom_mcp = opts.mcp_servers ~= nil
        state.mcp_servers = opts.mcp_servers
        local init_settled = false
        local function fail_init(msg)
            if init_settled then return end
            init_settled = true
            if opts.on_error then
                opts.on_error(msg)
            else
                add_system(msg)
            end
        end
        local on_line = make_reader(handle_line)
        local connection
        local on_err = make_reader(function(line)
            if not connection then return end
            table.insert(connection.stderr, line)
            if #connection.stderr > 100 then table.remove(connection.stderr, 1) end
        end)
        local job = vim.fn.jobstart(cmd, {
            cwd = state.cwd,
            stdout_buffered = false,
            stderr_buffered = false,
            on_stdout = function(_, data) on_line(data) end,
            on_stderr = function(_, data) on_err(data) end,
            on_exit = function(jid, code)
                if not state.connection or state.connection.job ~= jid then return end
                local conn = state.connection
                conn.job = nil
                state.job = nil
                state.status = "dead"
                state.loading = false
                set_activity(nil)
                state.prompt_in_flight = false
                state.rewind_pending = nil
                state.pending = {}
                conn.pending = {}
                for _, view in pairs(conn.views or {}) do
                    if view.state ~= state and view.on_connection_exit then pcall(view.on_connection_exit) end
                end
                if code ~= 0 then
                    local detail = #conn.stderr > 0 and (": " .. table.concat(conn.stderr, "\n")) or ""
                    local msg = "agent exited with code " .. tostring(code) .. detail
                    if not init_settled and opts.on_error then
                        fail_init(msg)
                    else
                        add_system(msg)
                    end
                elseif not init_settled and opts.on_error then
                    fail_init "agent exited before initialization"
                end
                if state.buf and vim.api.nvim_buf_is_valid(state.buf) then M.schedule_render() end
                notify_sidebar()
            end,
        })
        if job <= 0 then
            state.status = "error"
            fail_init "could not start the ACP agent"
            return false
        end
        connection = {
            job = job,
            owner_state = state,
            root_controller = M,
            next_id = 0,
            pending = {},
            stderr = state.stderr,
            views = {},
            pending_updates = {},
        }
        state.connection = connection
        state.job = job

        request("initialize", {
            protocolVersion = 1,
            clientCapabilities = {
                session = {
                    compaction = vim.empty_dict(),
                    notices = vim.empty_dict(),
                    promptSuggestions = vim.empty_dict(),
                    cursors = vim.empty_dict(),
                },
                subagents = vim.empty_dict(),
                plan = vim.empty_dict(),
            },
            clientInfo = { name = "nvim-acp", version = "0.1" },
        }, function(err, result)
            if err then
                state.status = "error"
                fail_init("initialize error: " .. json_text(err))
                return
            end
            init_settled = true
            state.agent_info = result and result.agentInfo or nil
            state.agent_capabilities = result and result.agentCapabilities or nil
            if not state.custom_mcp then state.mcp_servers = session_mcp_servers(state.agent_capabilities) end
            if opts.on_init then
                opts.on_init()
                return
            end
            if opts.resume then
                M.attach_session(opts.resume, { focus = opts.focus })
                return
            end
            request("session/new", {
                cwd = state.cwd,
                mcpServers = state.mcp_servers or {},
                systemPrompt = session_system_prompt(),
            }, function(err2, result2)
                if err2 then
                    state.status = "error"
                    add_system("session/new error: " .. json_text(err2))
                    return
                end
                state.session_id = result2 and result2.sessionId
                state.config_options = (result2 and result2.configOptions) or {}
                state.slash_items = slash_completion_items(result2 and result2.availableCommands)
                state.status = "ready"
                if register_view and state.session_id then register_view(state.session_id) end
                M.schedule_render()
                apply_start_config(opts, function()
                    capture_turn_config_baseline()
                    if type(opts.on_ready) == "function" then pcall(opts.on_ready) end
                    flush_prompts()
                    M.list_sessions()
                    notify_sidebar()
                end)
            end)
        end)
        return true
    end

    local function supports_images()
        local caps = state.agent_capabilities
        return not caps or (caps.promptCapabilities and caps.promptCapabilities.image)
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
        table.insert(state.attachments, {
            mime = mime,
            raw = data,
            data = vim.base64.encode(data),
            bytes = #data,
            thumbnail = true,
        })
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
        if state.rewind_pending or vim.api.nvim_get_current_buf() ~= buf or not draft_has_cursor(buf) then return end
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
        local ext = tostring(path):lower():match "%.([^./]+)$"
        local mimes =
            { png = "image/png", jpg = "image/jpeg", jpeg = "image/jpeg", webp = "image/webp", gif = "image/gif" }
        local mime = ext and mimes[ext]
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
        local choices = option_choices(opt)
        if #choices == 0 then
            vim.notify("ACP: no choices available for " .. label, vim.log.levels.WARN)
            return false
        end
        local id = option_id(opt)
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
        local message = "unknown " .. label .. ": " .. tostring(value) .. " (use :Acp " .. label .. " to pick)"
        if on_unknown then
            on_unknown(message)
        else
            vim.notify("ACP: " .. message, vim.log.levels.WARN)
        end
        return false
    end

    function M.set_config_option(config_id, value)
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
        local session_id = state.session_id
        if opt then
            opt.currentValue = value
            if state.buf and vim.api.nvim_buf_is_valid(state.buf) then sync_rule(state.buf) end
            M.schedule_render()
        end
        local params = {
            sessionId = session_id,
            configId = config_id,
            value = value,
        }
        if type(value) == "boolean" then params.type = "boolean" end
        request("session/set_config_option", params, function(err, result)
            if state.session_id ~= session_id then return end
            if err then
                if seq == state.config_seq and opt and opt.currentValue == value then
                    opt.currentValue = prev_value
                    if state.buf and vim.api.nvim_buf_is_valid(state.buf) then sync_rule(state.buf) end
                end
                add_system("set_config_option error: " .. json_text(err))
                M.schedule_render()
                return
            end
            if seq == state.config_seq and result and type(result.configOptions) == "table" then
                state.config_options = result.configOptions
                if state.buf and vim.api.nvim_buf_is_valid(state.buf) then sync_rule(state.buf) end
            end
            M.schedule_render()
        end)
        return true
    end

    function M.set_model(model)
        local opt = model_option()
        if not opt then
            vim.notify("ACP: agent does not advertise a model option", vim.log.levels.WARN)
            return false
        end
        return select_config_option(opt, model, "model", add_system)
    end

    function M.set_reasoning(level)
        local opt = reasoning_option()
        if not opt then
            vim.notify("ACP: agent does not advertise an effort option", vim.log.levels.WARN)
            return false
        end
        return select_config_option(opt, level, "effort")
    end

    function M.cycle_reasoning(step)
        local opt = reasoning_option()
        if not opt then
            vim.notify("ACP: agent does not advertise a reasoning option", vim.log.levels.WARN)
            return false
        end
        local choices = option_choices(opt)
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
        return M.set_config_option(option_id(opt), choices[next_idx].value)
    end

    function M.ask(text, attachments)
        if state.rewind_pending then return false end
        if state.read_only then
            vim.notify("ACP: subagent sessions are read-only", vim.log.levels.WARN)
            return false
        end
        local has_images = attachments and #attachments > 0
        if (not text or text == "") and not has_images then return false end
        text = text or ""
        if not transport_job() and not M.start { cmd = state.cmd, cwd = state.cwd } then return false end
        table.insert(state.prompt_queue, { text = text, attachments = attachments })
        flush_prompts()
        if #state.prompt_queue > 0 then M.schedule_render() end
        return true
    end

    function M.prompt(text) return M.ask(text) end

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
            return true
        end
        return false
    end

    function M.stop()
        local conn = state.connection
        local is_child = state.read_only or (conn and conn.owner_state ~= state)
        local buf = state.buf
        local job = conn and conn.job or state.job
        state.job = nil
        if is_child then
            if state.session_id then unregister_view(state.session_id) end
            if state.parent_controller and type(state.parent_controller._remove_child) == "function" then
                pcall(state.parent_controller._remove_child, state.session_id)
            end
        else
            if conn then conn.job = nil end
            if job then pcall(vim.fn.jobstop, job) end
            if conn then
                conn.pending = {}
                for _, view in pairs(conn.views or {}) do
                    if view.state ~= state and view.on_connection_exit then pcall(view.on_connection_exit) end
                end
                conn.views = {}
            end
            state.connection = nil
        end
        state.connection = is_child and conn or nil
        if is_child and state.session_id then unregister_view(state.session_id) end
        state.status = "dead"
        state.loading = false
        set_activity(nil)
        state.pending = {}
        state.prompt_in_flight = false
        state.rewind_pending = nil
        if buf and vim.api.nvim_buf_is_valid(buf) then M.schedule_render() end
        notify_sidebar()
    end

    function M.close()
        local buf = state.buf
        local wins = buf and vim.api.nvim_buf_is_valid(buf) and vim.fn.win_findbuf(buf) or {}
        for _, win in ipairs(wins) do
            if vim.api.nvim_win_is_valid(win) then pcall(vim.api.nvim_win_close, win, true) end
        end
        M.stop()
        if buf and vim.api.nvim_buf_is_valid(buf) then pcall(vim.api.nvim_buf_delete, buf, { force = true }) end
    end

    function M.buffer() return state.buf end

    function M._remove_child(id)
        if id and state.children then
            state.children[id] = nil
            state.updated_at = os.time()
            notify_sidebar()
        end
    end

    local function block_plain_text(block)
        if block.kind == "agent" or block.kind == "user" then
            return block.text or ""
        elseif block.kind == "tool" then
            return tool_summary(block, 120)
        elseif block.kind == "system" or block.kind == "plan" or block.kind == "separator" then
            return block.text or ""
        elseif block.kind == "notice" then
            local text = block.title or "Notice"
            if block.description and block.description ~= "" then text = text .. " · " .. block.description end
            return text
        elseif block.kind == "compaction" then
            local text = "Compaction · " .. tostring(block.status or "updated")
            if block.error and block.error ~= "" then text = text .. " · " .. tostring(block.error) end
            if block.summary and block.summary ~= "" then text = text .. "\n" .. block.summary end
            return text
        elseif block.kind == "session_message" then
            local header = "Session message"
            if block.sender then header = header .. " from " .. short_session_id(block.sender) end
            if block.recipient then header = header .. " to " .. short_session_id(block.recipient) end
            return header .. "\n" .. (block.text or "")
        end
        return block.text or ""
    end

    function M.transcript_text(all)
        local parts = {}
        for _, block in ipairs(state.blocks or {}) do
            local notice = system_notification(block)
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
                        parts[#parts + 1] = ("[%s] %s"):format(short_session_id(block.scope), text)
                    else
                        parts[#parts + 1] = text
                    end
                end
            else
                local text = block_plain_text(block)
                if text ~= "" then parts[#parts + 1] = text end
            end
        end
        if all then return table.concat(parts, "\n\n") end
        for i = #parts, 1, -1 do
            local block = state.blocks[i]
            if not block then break end
        end
        for i = #state.blocks, 1, -1 do
            local block = state.blocks[i]
            if block.kind == "agent" and (block.text or "") ~= "" then return block.text end
        end
        return table.concat(parts, "\n\n")
    end

    function M.last_reply() return M.transcript_text(false) end

    function M.config_choices()
        return config_choices()
    end

    function M.info()
        local model_opt = model_option()
        local effort_opt = reasoning_option()
        local background = 0
        for _, task in pairs(state.background_tasks or {}) do
            if task.status == "running" then background = background + 1 end
        end
        local children = 0
        for _, child in pairs(state.children or {}) do
            local info = type(child) == "table" and type(child.info) == "function" and child.info() or nil
            if info and info.status ~= "dead" and info.status ~= "error" then children = children + 1 end
        end
        local working = state.activity ~= nil
            or state.prompt_in_flight
            or state.status == "busy"
            or state.status == "loading"
            or state.status == "starting"
            or state.subagent_state == "running"
            or background > 0
        local parent_token
        if state.parent_controller and type(state.parent_controller.info) == "function" then
            local ok, pinfo = pcall(state.parent_controller.info)
            if ok and type(pinfo) == "table" then parent_token = pinfo.token end
        end
        return {
            status = state.status,
            session_id = state.session_id,
            agent = state.agent_info,
            busy = state.prompt_in_flight or state.status == "busy" or state.loading,
            working = working,
            buf = state.buf,
            token = state.token,
            name = state.name,
            harness = state.harness,
            title = state.session_title,
            session_title = state.session_title,
            cwd = state.cwd,
            root = state.root,
            read_only = state.read_only,
            parent_session_id = state.parent_session_id,
            parent_token = parent_token,
            parent_address = state.parent_address,
            model = model_opt and model_opt.currentValue or nil,
            model_label = model_opt and option_label(model_opt) or nil,
            effort = effort_opt and effort_opt.currentValue or nil,
            effort_label = effort_opt and option_label(effort_opt) or nil,
            depth = state.depth or 0,
            background = background,
            children = children,
            usage = state.usage,
            subagent_state = state.subagent_state,
            requires_action = state.status == "requires_action" or state.subagent_state == "requires_action",
            failed = state.status == "error" or state.status == "dead",
            phase = state.activity,
            queue = #(state.prompt_queue or {}),
            turn_seq = state.turn_seq,
            updated_at = state.updated_at,
            started_at = state.started_at,
        }
    end

    function M.focus(focus)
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

    setup_buffer_events = function(buf)
        local group = vim.api.nvim_create_augroup("acp_session_" .. buf, { clear = true })
        vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
            group = group,
            callback = function()
                reset_inline_images()
                if host_window() then
                    M.schedule_render()
                    schedule_inline_refresh()
                end
            end,
        })
        vim.api.nvim_create_autocmd("WinClosed", {
            group = group,
            callback = function(ev)
                if state.host_win == tonumber(ev.match) then state.host_win = nil end
            end,
        })
        vim.api.nvim_create_autocmd("BufWipeout", {
            group = group,
            buffer = buf,
            callback = function()
                vim.schedule(function()
                    if vim.api.nvim_buf_is_valid(buf) then return end
                    M.stop()
                    close_preview()
                    clear_all_images()
                    vim.api.nvim_del_augroup_by_id(group)
                    on_wipe(M)
                end)
            end,
        })
        vim.api.nvim_create_autocmd({ "BufEnter", "BufWinEnter", "WinEnter", "InsertLeave" }, {
            group = group,
            buffer = buf,
            callback = function() sync_editability(buf) end,
        })
        vim.api.nvim_create_autocmd("CursorMovedI", {
            group = group,
            buffer = buf,
            callback = function()
                if draft_has_cursor(buf) or state.rewind_pending then return end
                if in_inline_edit(buf) then return end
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
                if changed_buf ~= state.buf or state.rendering or not state.inline_edit then return end
                local edit = state.inline_edit
                if not edit.first then return end
                local rs = edit.first
                local count = edit.nlines or #edit.lines
                local re = rs + count
                local delta = new_last - last
                if last <= rs then
                    if first == rs and last == rs then
                        edit.nlines = math.max(0, count + delta)
                    else
                        edit.first = math.max(0, rs + delta)
                    end
                elseif first >= re then
                    if first == re and last == re then edit.nlines = math.max(0, count + delta) end
                else
                    if first < rs then
                        edit.first = first
                        edit.nlines = math.max(0, (re + delta) - first)
                    else
                        edit.nlines = math.max(0, count + delta)
                    end
                end
            end,
        })
        vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "TextChangedP" }, {
            group = group,
            buffer = buf,
            callback = function()
                ensure_draft(buf)
                local edit = state.inline_edit
                if edit and edit.first and not state.rendering then
                    if (edit.nlines or 0) < 1 then
                        state.rendering = true
                        local ok = pcall(set_lines, buf, edit.first, edit.first, { "" })
                        state.rendering = false
                        if not ok then return end
                        edit.nlines = 1
                        edit.lines = { "" }
                    else
                        local first, last = inline_range()
                        edit.lines = vim.api.nvim_buf_get_lines(buf, first, last, false)
                    end
                end
                local start = draft_range(buf)
                local buffer_transcript = vim.api.nvim_buf_get_lines(buf, 0, start, false)
                if not vim.deep_equal(state.transcript, buffer_transcript) then
                    if edit and edit.first and edit.render_first then
                        local expected = {}
                        for i = 1, edit.render_first do
                            expected[#expected + 1] = state.transcript[i]
                        end
                        for _, line in ipairs(edit.lines) do
                            expected[#expected + 1] = line
                        end
                        local tail_start = edit.render_first + (edit.render_count or #edit.lines) + 1
                        for i = tail_start, #state.transcript do
                            expected[#expected + 1] = state.transcript[i]
                        end
                        if vim.deep_equal(expected, buffer_transcript) then
                            state.transcript = expected
                            edit.render_count = #edit.lines
                            sync_rule(buf)
                            sync_editability(buf)
                            update_input_decorations()
                            sync_image_rows(buf)
                            refresh_inline_images()
                            return
                        end
                    end
                    M.render()
                    return
                end
                sync_rule(buf)
                sync_editability(buf)
                update_input_decorations()
                sync_image_rows(buf)
                refresh_inline_images()
            end,
        })
        vim.api.nvim_create_autocmd("CursorMoved", {
            group = group,
            buffer = buf,
            callback = function()
                sync_editability(buf)
                if state.preview then close_preview() end
                if #(state.pending_rows or {}) > 0 or #(state.image_cards or {}) > 0 then refresh_inline_images() end
            end,
        })
        vim.api.nvim_create_autocmd("WinScrolled", {
            group = group,
            callback = function()
                if #(state.pending_rows or {}) > 0 or #(state.image_cards or {}) > 0 then refresh_inline_images() end
            end,
        })
        vim.api.nvim_create_autocmd("BufWipeout", {
            group = group,
            callback = function(ev)
                if state.preview and ev.buf == state.preview.buf then close_preview() end
            end,
        })
    end

    local function complete_config_option(opt, arglead)
        if not opt then return {} end
        local out = {}
        local lead = (arglead or ""):lower()
        for _, item in ipairs(option_choices(opt)) do
            local value = tostring(item.value)
            if value:lower():sub(1, #lead) == lead then out[#out + 1] = value end
        end
        return out
    end

    function M.complete_model(arglead)
        local choices = option_choices(model_option())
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

    function M.complete_reasoning(arglead) return complete_config_option(reasoning_option(), arglead) end

    return M
end

local function session_at(buf)
    for _, session in ipairs(sessions) do
        if session.buffer() == buf then return session end
    end
end

local function make_session()
    return new_session(function(closed)
        for i, candidate in ipairs(sessions) do
            if candidate == closed then
                table.remove(sessions, i)
                break
            end
        end
        if last == closed then last = sessions[#sessions] end
        for name, candidate in pairs(named_sessions) do
            if candidate == closed then named_sessions[name] = nil end
        end
        notify_sidebar()
    end, function(items) session_list_cache = items or {} end)
end

local function add_session()
    local session = make_session()
    sessions[#sessions + 1] = session
    return session
end

create_child_session = function(parent, ctx, info)
    if not ctx or not ctx.connection then return nil end
    local child = add_session()
    local ok, attached = pcall(child._attach_child, ctx, info)
    if not ok or not attached then
        for i, candidate in ipairs(sessions) do
            if candidate == child then
                table.remove(sessions, i)
                break
            end
        end
        pcall(child.stop)
        vim.notify("ACP: could not create child session: " .. tostring(attached or ok), vim.log.levels.WARN)
        return nil
    end
    notify_sidebar()
    return child
end

local function remove_session(target)
    for i, candidate in ipairs(sessions) do
        if candidate == target then
            table.remove(sessions, i)
            break
        end
    end
    if last == target then last = sessions[#sessions] end
    for name, candidate in pairs(named_sessions) do
        if candidate == target then named_sessions[name] = nil end
    end
end

local function session_info(session)
    local ok, info = pcall(session.info)
    if not ok or type(info) ~= "table" then return nil end
    if info.status == "dead" or info.status == "error" then return nil end
    return info
end

local function session_address(info)
    return info and (info.name or info.session_id or info.token) or nil
end

local function remember_harness_options(controller, harness)
    if type(harness) ~= "string" or harness == "" then return end
    local ok, choices = pcall(controller.config_choices)
    if ok and type(choices) == "table" and (choices.model or choices.effort) then
        harness_options_cache[harness] = choices
    end
end

local function session_by_address(address)
    if type(address) ~= "string" or address == "" then return nil end
    local by_name = named_sessions[address]
    if by_name then
        local info = session_info(by_name)
        if info then return by_name, info end
        named_sessions[address] = nil
    end
    for _, session in ipairs(sessions) do
        local info = session_info(session)
        if
            info
            and (info.name == address or info.session_id == address or info.token == address)
        then
            return session, info
        end
    end
    return nil
end

local function session_from_context(ctx)
    if type(ctx) ~= "table" then return nil end
    if type(ctx.session_token) == "string" and ctx.session_token ~= "" then
        for _, session in ipairs(sessions) do
            local info = session_info(session)
            if info and info.token == ctx.session_token then return session, info end
        end
    end
    if type(ctx.session_id) == "string" and ctx.session_id ~= "" then
        for _, session in ipairs(sessions) do
            local info = session_info(session)
            if info and info.session_id == ctx.session_id then return session, info end
        end
    end
    return nil
end

local function spawn_worker(name, harness, opts)
    opts = type(opts) == "table" and opts or {}
    if type(name) ~= "string" or not name:match "^[A-Za-z0-9_.-]+$" then
        return nil, "Worker name must contain only letters, digits, underscores, dots, or hyphens."
    end
    local hcmd = harness_command(harness)
    if not hcmd then return nil, "Unknown agent harness." end
    if session_by_address(name) then return nil, name .. " is already running." end
    local target_cwd = opts.cwd and opts.cwd ~= "" and normalize_cwd(opts.cwd) or vim.fn.getcwd()
    local controller = add_session()
    named_sessions[name] = controller
    local ok = controller.start {
        cmd = hcmd,
        cwd = target_cwd,
        name = name,
        harness = harness,
        model = opts.model,
        effort = opts.effort,
        parent_address = opts.caller_address,
        show = false,
        focus = false,
        on_ready = function() remember_harness_options(controller, harness) end,
    }
    if not ok then
        named_sessions[name] = nil
        remove_session(controller)
        return nil, "Could not start the ACP worker."
    end
    if #vim.api.nvim_list_uis() > 0 then
        controller.open_split { focus = false }
    else
        controller.buffer()
    end
    local prompt = opts.prompt
    if type(prompt) == "string" and prompt ~= "" then
        if type(opts.caller_address) == "string" and opts.caller_address ~= "" then
            prompt = ("[from %s]\n%s"):format(opts.caller_address, prompt)
        end
        controller.ask(prompt)
    end
    notify_sidebar()
    return controller
end

local function selected()
    last = session_at(vim.api.nvim_get_current_buf()) or last or add_session()
    return last
end

local function split_for_new_session(show)
    if show == false or #vim.api.nvim_list_uis() == 0 then return end
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if session_at(vim.api.nvim_win_get_buf(win)) then
            if not pcall(vim.cmd, "belowright vsplit") then vim.cmd "tab split" end
            break
        end
    end
end

local function format_session_item(item, current_id)
    local title = type(item.title) == "string" and item.title:gsub("%s+", " "):match "^%s*(.-)%s*$" or ""
    if title == "" then title = "(untitled)" end
    if #title > 60 then title = title:sub(1, 57) .. "..." end
    local id = tostring(item.sessionId or "")
    local short_id = #id > 12 and id:sub(1, 12) or id
    local when
    if type(item.updatedAt) == "string" then
        local y, mo, d, h, mi = item.updatedAt:match "^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d)"
        if y then when = ("%s-%s-%s %s:%s"):format(y, mo, d, h, mi) end
    end
    local label = when and (when .. " · " .. title) or title
    label = label .. " (" .. short_id .. ")"
    if current_id and id == current_id then label = label .. " (current)" end
    return label
end

for _, method in ipairs {
    "start",
    "ask",
    "prompt",
    "cancel",
    "stop",
    "close",
    "buffer",
    "info",
    "render",
    "schedule_render",
    "attach_image_data",
    "attach_image_file",
    "paste_image",
    "clear_attachments",
    "preview_under_cursor",
    "set_model",
    "set_reasoning",
    "cycle_reasoning",
    "set_config_option",
    "edit_turn",
    "rewind_from",
    "show",
    "focus",
    "is_empty",
    "list_sessions",
    "attach_session",
    "last_reply",
    "transcript_text",
    "edit_at_cursor",
    "rewind_at_cursor",
    "cancel_edit",
} do
    M[method] = function(...) return selected()[method](...) end
end

function M.sidebar_sessions()
    local out = {}
    for _, session in ipairs(sessions) do
        local ok, info = pcall(session.info)
        if ok and type(info) == "table" then
            out[#out + 1] = {
                token = info.token,
                session_id = info.session_id,
                title = info.title or info.name,
                name = info.name,
                harness = info.harness,
                root = info.root or (info.cwd and normalize_cwd(info.cwd)) or "",
                cwd = info.cwd,
                status = info.status,
                working = info.working == true,
                phase = info.phase,
                background = info.background or 0,
                children = info.children or 0,
                queue = info.queue or 0,
                depth = info.depth or 0,
                parent_token = info.parent_token,
                parent_key = info.parent_token,
                requires_action = info.requires_action == true,
                failed = info.failed == true,
                read_only = info.read_only == true,
                buf = info.buf,
                usage = info.usage,
                started_at = info.started_at,
                updated_at = info.updated_at,
            }
        end
    end
    return out
end

function M.current_session_token()
    local cur = session_at(vim.api.nvim_get_current_buf())
    if cur then
        local ok, info = pcall(cur.info)
        if ok and type(info) == "table" then return info.token end
    end
    if last then
        local ok, info = pcall(last.info)
        if ok and type(info) == "table" then return info.token end
    end
    return nil
end

function M.focus_session(token)
    if token == nil then return false end
    token = tostring(token)
    for _, session in ipairs(sessions) do
        local ok, info = pcall(session.info)
        if ok and type(info) == "table" and (tostring(info.token) == token or tostring(info.session_id) == token) then
            return session.focus(true)
        end
    end
    return false
end

function M.pick_harness(on_choice)
    local installed, missing = {}, {}
    for _, harness in ipairs(configured_harnesses()) do
        local available = vim.fn.executable(harness.cmd[1]) == 1
        local item = {
            value = harness.name,
            name = harness.name,
            cmd = harness.cmd,
            installed = available,
        }
        if available then
            installed[#installed + 1] = item
        else
            missing[#missing + 1] = item
        end
    end
    local choices = {}
    for _, item in ipairs(installed) do
        choices[#choices + 1] = item
    end
    for _, item in ipairs(missing) do
        choices[#choices + 1] = item
    end
    if #choices == 0 then
        vim.notify("ACP: no harnesses configured; set vim.g.coterie in init.lua", vim.log.levels.WARN)
        return false
    end
    vim.ui.select(choices, {
        prompt = "Start ACP harness",
        format_item = function(item)
            local suffix = item.installed and "" or " (not installed)"
            return item.name .. suffix
        end,
    }, function(choice)
        if on_choice then on_choice(choice) end
    end)
    return true
end

function M.new_thread(opts)
    opts = opts or {}
    local open_opts = {
        cwd = opts.cwd,
        harness = opts.harness,
        cmd = opts.cmd,
        focus = true,
    }
    if open_opts.cmd == nil and open_opts.harness then open_opts.cmd = harness_command(open_opts.harness) end
    return M.open(open_opts)
end

function M.open(opts)
    opts = opts or {}
    if opts.cmd == nil and opts.harness == nil and not vim.g.acp_cmd then
        return M.pick_harness(function(choice)
            if not choice then return end
            local next_opts = vim.tbl_extend("force", {}, opts)
            next_opts.cmd = choice.cmd
            next_opts.harness = choice.value
            M.open(next_opts)
        end)
    end
    if opts.cmd == nil and opts.harness then
        opts.cmd = harness_command(opts.harness)
        if not opts.cmd then
            vim.notify("ACP: unknown harness: " .. tostring(opts.harness), vim.log.levels.WARN)
            return false
        end
    end
    split_for_new_session(opts.show)
    last = add_session()
    if opts.name then named_sessions[opts.name] = last end
    return last.start(opts)
end

local function mcp_result(text, is_error) return { text = tostring(text or ""), isError = is_error == true } end

local function format_choice_values(list)
    if not list or #list == 0 then return "none" end
    local out = {}
    for _, item in ipairs(list) do
        local value = tostring(item.value)
        local name = item.name and tostring(item.name) or ""
        if name ~= "" and name ~= value then
            out[#out + 1] = value .. " (" .. name .. ")"
        else
            out[#out + 1] = value
        end
    end
    return table.concat(out, ", ")
end

local function status_line(info)
    local state = info.status
    if info.busy then state = "working" end
    if info.failed then state = "failed" end
    local parts = {
        ("%s [%s] %s"):format(
            tostring(session_address(info) or "?"),
            tostring(info.harness or "agent"),
            tostring(state)
        ),
    }
    if info.session_id then parts[#parts + 1] = "session=" .. tostring(info.session_id) end
    if info.model_label or info.model then
        parts[#parts + 1] = "model=" .. tostring(info.model_label or info.model)
    end
    if info.effort_label or info.effort then
        parts[#parts + 1] = "effort=" .. tostring(info.effort_label or info.effort)
    end
    if info.parent_address then parts[#parts + 1] = "parent=" .. tostring(info.parent_address) end
    if (info.background or 0) > 0 then parts[#parts + 1] = ("background=%d"):format(info.background) end
    if (info.queue or 0) > 0 then parts[#parts + 1] = ("queued=%d"):format(info.queue) end
    if (info.children or 0) > 0 then parts[#parts + 1] = ("children=%d"):format(info.children) end
    if info.working and not info.busy then parts[#parts + 1] = "active" end
    return table.concat(parts, " · ")
end

local function worker_busy(info)
    return info.status == "starting"
        or info.status == "loading"
        or info.status == "busy"
        or info.busy == true
        or (info.queue or 0) > 0
end

local function agent_message_text(caller_info, target_info, message)
    local caller_address = session_address(caller_info)
    local target_address = session_address(target_info)
    if caller_address and caller_address ~= target_address then
        return ("[from %s]\n%s"):format(caller_address, message)
    end
    return message
end

local function ask_agent_reply(controller, before_turn, timeout)
    local done = vim.wait(timeout * 1000, function()
        local info = session_info(controller)
        if not info then return true end
        local turn = tonumber(info.turn_seq) or 0
        return turn > before_turn and not worker_busy(info)
    end, 100)
    local info = session_info(controller)
    if not info then return nil, "Agent exited before replying." end
    if not done then return nil, "Timed out waiting for agent:\n" .. status_line(info) end
    local text = controller.transcript_text(false)
    if text == "" then text = "(no reply)" end
    return text
end

function M.mcp_tool(name, args, ctx)
    args = type(args) == "table" and args or {}
    local caller_session, caller_info = session_from_context(ctx)
    if name == "launch_agent_ui" then
        local wname = args.name
        local harness = args.harness
        local controller, err = spawn_worker(wname, harness, {
            cwd = args.cwd,
            prompt = args.prompt,
            model = args.model,
            effort = args.effort,
            caller_address = session_address(caller_info),
        })
        if not controller then return mcp_result(err or "Could not launch agent.", true) end
        local info = session_info(controller) or {}
        local text = ("Opened %s (%s) in a Neovim split."):format(tostring(wname), tostring(harness))
        if type(args.model) == "string" and args.model ~= "" then
            text = text .. " Model requested: " .. args.model .. "."
        end
        if type(args.effort) == "string" and args.effort ~= "" then
            text = text .. " Effort requested: " .. args.effort .. "."
        end
        if info.session_id then text = text .. " Session " .. tostring(info.session_id) .. "." end
        return mcp_result(text, false)
    elseif name == "list_harnesses" then
        local lines = {}
        for _, harness in ipairs(configured_harnesses()) do
            for _, session in ipairs(sessions) do
                local info = session_info(session)
                if info and info.harness == harness.name then
                    remember_harness_options(session, harness.name)
                end
            end
            local installed = vim.fn.executable(harness.cmd[1]) == 1
            local choices = harness_options_cache[harness.name]
            local line = ("- %s (%s)"):format(harness.name, installed and "installed" or "not installed")
            if choices then
                line = line
                    .. ("\n  models: %s\n  efforts: %s"):format(
                        format_choice_values(choices.model),
                        format_choice_values(choices.effort)
                    )
            else
                line = line .. " — models/effort unknown until a session starts"
            end
            lines[#lines + 1] = line
        end
        if #lines == 0 then return mcp_result("No harnesses configured in vim.g.coterie.", true) end
        return mcp_result(table.concat(lines, "\n"), false)
    elseif name == "send_agent" then
        local controller, target_info = session_by_address(args.name)
        if not controller then return mcp_result("No running agent named " .. tostring(args.name) .. ".", true) end
        if type(args.message) ~= "string" or args.message == "" then
            return mcp_result("message must be a non-empty string.", true)
        end
        local message = agent_message_text(caller_info, target_info, args.message)
        if not controller.ask(message) then
            return mcp_result("Could not queue the message for " .. tostring(args.name) .. ".", true)
        end
        return mcp_result("Queued message for " .. tostring(args.name) .. ".", false)
    elseif name == "ask_agent" then
        local controller, target_info = session_by_address(args.name)
        if not controller then return mcp_result("No running agent named " .. tostring(args.name) .. ".", true) end
        if type(args.message) ~= "string" or args.message == "" then
            return mcp_result("message must be a non-empty string.", true)
        end
        local before_turn = tonumber(target_info and target_info.turn_seq) or 0
        local message = agent_message_text(caller_info, target_info, args.message)
        if not controller.ask(message) then
            return mcp_result("Could not queue the message for " .. tostring(args.name) .. ".", true)
        end
        local timeout = tonumber(args.timeout_seconds) or 600
        timeout = math.max(1, math.min(timeout, 3600))
        local reply, err = ask_agent_reply(controller, before_turn, timeout)
        if not reply then return mcp_result(err, true) end
        return mcp_result(reply, false)
    elseif name == "wait_agent" then
        local names = args.names
        local targets = {}
        if type(names) == "table" and #names > 0 then
            for _, wname in ipairs(names) do
                local controller, info = session_by_address(wname)
                if not controller then
                    return mcp_result("No running agent named " .. tostring(wname) .. ".", true)
                end
                if controller == caller_session then
                    return mcp_result("Cannot wait on the calling session itself.", true)
                end
                targets[#targets + 1] = {
                    name = session_address(info) or tostring(wname),
                    controller = controller,
                }
            end
        else
            local seen = {}
            for wname, controller in pairs(named_sessions) do
                if controller ~= caller_session and not seen[controller] then
                    seen[controller] = true
                    local info = session_info(controller)
                    if info then
                        targets[#targets + 1] = {
                            name = session_address(info) or wname,
                            controller = controller,
                        }
                    end
                end
            end
            table.sort(targets, function(a, b) return a.name < b.name end)
        end
        if #targets == 0 then return mcp_result("No other named agents are running.", false) end
        local timeout = tonumber(args.timeout_seconds) or 600
        timeout = math.max(1, math.min(timeout, 3600))
        local any = args.any == true
        local function is_idle(target)
            local info = session_info(target.controller)
            if not info then return true end
            return not worker_busy(info)
        end
        local function settled()
            if any then
                for _, target in ipairs(targets) do
                    if is_idle(target) then return true end
                end
                return false
            end
            for _, target in ipairs(targets) do
                if not is_idle(target) then return false end
            end
            return true
        end
        local completed = vim.wait(timeout * 1000, settled, 100)
        local lines = {}
        for _, target in ipairs(targets) do
            local info = session_info(target.controller)
            if info then lines[#lines + 1] = "- " .. target.name .. ": " .. status_line(info) end
        end
        if not completed then
            return mcp_result("Timed out waiting for agents:\n" .. table.concat(lines, "\n"), true)
        end
        return mcp_result(table.concat(lines, "\n"), false)
    elseif name == "read_agent" then
        local controller = session_by_address(args.name)
        if not controller then return mcp_result("No running agent named " .. tostring(args.name) .. ".", true) end
        local text = controller.transcript_text(args.all == true)
        if text == "" then text = "(no transcript yet)" end
        return mcp_result(text, false)
    elseif name == "list_agents" then
        local lines = {}
        for _, session in ipairs(sessions) do
            local info = session_info(session)
            if info then
                remember_harness_options(session, info.harness)
                local prefix = (caller_session == session) and "- (you) " or "- "
                lines[#lines + 1] = prefix .. status_line(info)
            end
        end
        if #lines == 0 then return mcp_result("No agents are running.", false) end
        return mcp_result(table.concat(lines, "\n"), false)
    elseif name == "stop_agent" then
        local controller = session_by_address(args.name)
        if not controller then return mcp_result("No running agent named " .. tostring(args.name) .. ".", true) end
        for alias, candidate in pairs(named_sessions) do
            if candidate == controller then named_sessions[alias] = nil end
        end
        controller.close()
        notify_sidebar()
        return mcp_result("Stopped " .. tostring(args.name) .. ".", false)
    end
    return mcp_result("Unknown tool: " .. tostring(name), true)
end

function M.complete_session(arglead)
    local query = vim.trim(arglead or "")
    local entries = {}
    for _, item in ipairs(session_list_cache) do
        local id = tostring(item.sessionId or "")
        if id ~= "" then
            local title = type(item.title) == "string" and item.title:gsub("%s+", " ") or ""
            local when = nil
            if type(item.updatedAt) == "string" then
                local y, mo, d, h, mi = item.updatedAt:match "^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d)"
                if y then when = ("%s-%s-%s %s:%s"):format(y, mo, d, h, mi) end
            end
            entries[#entries + 1] = {
                id = id,
                title = title,
                when = when,
                text = title ~= "" and (title .. " " .. id) or id,
            }
        end
    end
    local matched = query == "" and entries or vim.fn.matchfuzzy(entries, query, { key = "text" })
    local out = {}
    for _, entry in ipairs(matched) do
        local menu = entry.title
        if entry.when then menu = menu ~= "" and (menu .. " · " .. entry.when) or entry.when end
        out[#out + 1] = {
            word = entry.id,
            menu = menu,
            info = (entry.title ~= "" and (entry.title .. "\n") or "") .. entry.id,
        }
    end
    return out
end

function M.resume(session_id, opts)
    opts = opts or {}
    local cur = session_at(vim.api.nvim_get_current_buf())

    local function attach_target(target, reuse_probe)
        local target_cwd = type(target) == "table" and target.cwd or opts.cwd
        if reuse_probe then
            split_for_new_session(opts.show)
            sessions[#sessions + 1] = reuse_probe
            last = reuse_probe
            if opts.show ~= false then reuse_probe.show(false) end
            return reuse_probe.attach_session(target, { focus = opts.focus ~= false })
        end
        if cur then
            local info = cur.info()
            if info.status == "ready" and cur.is_empty() then
                return cur.attach_session(target, { focus = opts.focus ~= false })
            elseif info.status == "dead" or info.status == "error" then
                return cur.start {
                    cmd = opts.cmd,
                    cwd = target_cwd,
                    resume = target,
                    show = opts.show,
                    focus = opts.focus ~= false,
                }
            end
        end
        return M.open {
            cmd = opts.cmd,
            cwd = target_cwd,
            resume = target,
            show = opts.show,
            focus = opts.focus ~= false,
        }
    end

    if session_id and session_id ~= "" then
        local target = { sessionId = session_id }
        for _, item in ipairs(session_list_cache) do
            if item.sessionId == session_id then
                target = item
                break
            end
        end
        return attach_target(target)
    end

    local function pick_from(items, reuse_probe)
        if not items or #items == 0 then
            if reuse_probe then reuse_probe.stop() end
            vim.notify("ACP: no resumable sessions found for this directory", vim.log.levels.INFO)
            return
        end
        local current_id = cur and cur.info().session_id or nil
        vim.ui.select(items, {
            prompt = "Resume ACP session",
            format_item = function(item) return format_session_item(item, current_id) end,
        }, function(chosen)
            if not chosen then
                if reuse_probe then reuse_probe.stop() end
                return
            end
            attach_target(chosen, reuse_probe)
        end)
    end

    local active = (cur and cur.info().status == "ready" and cur) or (last and last.info().status == "ready" and last)
    if active and not opts.cmd then
        return active.list_sessions(function(items, err)
            if err then
                vim.notify("ACP: " .. err, vim.log.levels.WARN)
                return
            end
            pick_from(items)
        end)
    end

    local function start_probe(cmd)
        local probe = make_session()
        return probe.start {
            cmd = cmd,
            cwd = opts.cwd,
            show = false,
            on_error = function(err)
                probe.stop()
                vim.notify("ACP: " .. err, vim.log.levels.WARN)
            end,
            on_init = function()
                probe.list_sessions(function(items, err)
                    if err then
                        probe.stop()
                        vim.notify("ACP: " .. err, vim.log.levels.WARN)
                        return
                    end
                    pick_from(items, probe)
                end)
            end,
        }
    end
    if opts.cmd or vim.g.acp_cmd then return start_probe(opts.cmd or vim.g.acp_cmd) end
    return M.pick_harness(function(choice)
        if choice then start_probe(choice.cmd) end
    end)
end

for _, method in ipairs { "complete_model", "complete_reasoning" } do
    M[method] = function(arglead)
        local session = session_at(vim.api.nvim_get_current_buf()) or last
        return session and session[method](arglead) or {}
    end
end

vim.api.nvim_set_hl(0, "AcpRule", { link = "NonText", default = true })
vim.api.nvim_set_hl(0, "AcpHint", { link = "Comment", default = true })
vim.api.nvim_set_hl(0, "AcpUser", { link = "CursorLine", default = true })
vim.api.nvim_set_hl(0, "AcpAttachment", { link = "Title", default = true })
vim.api.nvim_set_hl(0, "AcpActivity", { link = "AcpRule", default = true })
vim.api.nvim_create_autocmd("BufEnter", {
    group = vim.api.nvim_create_augroup("acp_sessions", { clear = true }),
    callback = function(ev) last = session_at(ev.buf) or last end,
})

return M
