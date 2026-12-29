local uv = vim.uv or vim.loop

local M = {}

local MAX_FILE_BYTES = 25 * 1024 * 1024

M.MIME_BY_EXT = {
    png = "image/png",
    jpg = "image/jpeg",
    jpeg = "image/jpeg",
    webp = "image/webp",
    gif = "image/gif",
    bmp = "image/bmp",
    tif = "image/tiff",
    tiff = "image/tiff",
}

local EXT_BY_MIME = {
    ["image/png"] = "png",
    ["image/jpeg"] = "jpg",
    ["image/jpg"] = "jpg",
    ["image/webp"] = "webp",
    ["image/gif"] = "gif",
    ["image/bmp"] = "bmp",
    ["image/tiff"] = "tiff",
}

function M.mime_for_path(path)
    if type(path) ~= "string" or path == "" then return nil end
    local ext = path:lower():match "%.([^./\\]+)$"
    return ext and M.MIME_BY_EXT[ext] or nil
end

function M.ext_for_mime(mime)
    if type(mime) ~= "string" then return "img" end
    return EXT_BY_MIME[mime:lower()] or "img"
end

local function u16be(raw, pos)
    local a, b = raw:byte(pos, pos + 1)
    if not b then return nil end
    return a * 256 + b
end

local function u16le(raw, pos)
    local a, b = raw:byte(pos, pos + 1)
    if not b then return nil end
    return a + b * 256
end

local function u24le(raw, pos)
    local a, b, c = raw:byte(pos, pos + 2)
    if not c then return nil end
    return a + b * 256 + c * 65536
end

local function u32be(raw, pos)
    local a, b, c, d = raw:byte(pos, pos + 3)
    if not d then return nil end
    return ((a * 256 + b) * 256 + c) * 256 + d
end

function M.png_dimensions(raw)
    if type(raw) ~= "string" or #raw < 24 then return nil end
    if raw:sub(1, 8) ~= "\137PNG\r\n\26\n" then return nil end
    local w, h = u32be(raw, 17), u32be(raw, 21)
    if not w or not h or w == 0 or h == 0 then return nil end
    return w, h
end

function M.jpeg_dimensions(raw)
    if type(raw) ~= "string" or #raw < 4 then return nil end
    if raw:byte(1) ~= 0xFF or raw:byte(2) ~= 0xD8 then return nil end
    local i, len = 3, #raw
    while i <= len do
        if raw:byte(i) ~= 0xFF then return nil end
        while i <= len and raw:byte(i) == 0xFF do
            i = i + 1
        end
        if i > len then return nil end
        local marker = raw:byte(i)
        i = i + 1
        if marker == 0xD9 or marker == 0xDA then return nil end
        if marker ~= 0x01 and not (marker >= 0xD0 and marker <= 0xD8) then
            local seg_len = u16be(raw, i)
            if not seg_len or seg_len < 2 or i + seg_len - 1 > len then return nil end
            if marker >= 0xC0 and marker <= 0xCF and marker ~= 0xC4 and marker ~= 0xC8 and marker ~= 0xCC then
                local h, w = u16be(raw, i + 3), u16be(raw, i + 5)
                if w and h and w > 0 and h > 0 then return w, h end
                return nil
            end
            i = i + seg_len
        end
    end
    return nil
end

function M.gif_dimensions(raw)
    if type(raw) ~= "string" or #raw < 10 then return nil end
    local sig = raw:sub(1, 6)
    if sig ~= "GIF87a" and sig ~= "GIF89a" then return nil end
    local w, h = u16le(raw, 7), u16le(raw, 9)
    if not w or not h or w == 0 or h == 0 then return nil end
    return w, h
end

function M.webp_dimensions(raw)
    if type(raw) ~= "string" or #raw < 30 then return nil end
    if raw:sub(1, 4) ~= "RIFF" or raw:sub(9, 12) ~= "WEBP" then return nil end
    local chunk = raw:sub(13, 16)
    if chunk == "VP8 " then
        if raw:byte(24) ~= 0x9D or raw:byte(25) ~= 0x01 or raw:byte(26) ~= 0x2A then return nil end
        local w, h = u16le(raw, 27), u16le(raw, 29)
        if not w or not h then return nil end
        w, h = w % 16384, h % 16384
        if w > 0 and h > 0 then return w, h end
    elseif chunk == "VP8L" then
        if raw:byte(21) ~= 0x2F then return nil end
        local b0, b1, b2, b3 = raw:byte(22, 25)
        if not b3 then return nil end
        local w = (b0 + (b1 % 64) * 256) + 1
        local h = (math.floor(b1 / 64) + b2 * 4 + (b3 % 16) * 1024) + 1
        if w > 0 and h > 0 then return w, h end
    elseif chunk == "VP8X" then
        local w, h = u24le(raw, 25), u24le(raw, 28)
        if not w or not h then return nil end
        w, h = w + 1, h + 1
        if w > 0 and h > 0 then return w, h end
    end
    return nil
end

function M.dimensions(raw)
    if type(raw) ~= "string" or #raw < 10 then return nil end
    local w, h = M.png_dimensions(raw)
    if w then return w, h end
    w, h = M.jpeg_dimensions(raw)
    if w then return w, h end
    w, h = M.gif_dimensions(raw)
    if w then return w, h end
    return M.webp_dimensions(raw)
end

local detected_tool
function M.detect_tool()
    if detected_tool ~= nil then return detected_tool or nil end
    if vim.fn.executable "magick" == 1 then
        detected_tool = "magick"
    elseif vim.fn.executable "convert" == 1 then
        detected_tool = "convert"
    elseif vim.fn.executable "sips" == 1 then
        detected_tool = "sips"
    elseif vim.fn.executable "ffmpeg" == 1 then
        detected_tool = "ffmpeg"
    else
        detected_tool = false
    end
    return detected_tool or nil
end

function M.convert_to_png_async(raw, mime, path, on_done)
    if type(raw) == "string" and M.png_dimensions(raw) then return on_done(raw) end
    local tool = M.detect_tool()
    if not tool then return on_done(nil) end
    local existing_path = type(path) == "string" and uv.fs_stat(path) and path or nil
    if tool == "magick" or tool == "convert" then
        local argv = existing_path and { tool, existing_path .. "[0]", "-auto-orient", "png:-" }
            or { tool, "-[0]", "-auto-orient", "png:-" }
        local opts = existing_path and { text = false } or { stdin = raw, text = false }
        local ok = pcall(
            vim.system,
            argv,
            opts,
            vim.schedule_wrap(function(res)
                if res and res.code == 0 and res.stdout and M.png_dimensions(res.stdout) then
                    on_done(res.stdout)
                else
                    on_done(nil)
                end
            end)
        )
        if not ok then on_done(nil) end
        return
    end
    if tool == "sips" then
        local tmp_in
        local src = existing_path
        if not src then
            if type(raw) ~= "string" then return on_done(nil) end
            tmp_in = vim.fn.tempname() .. "." .. M.ext_for_mime(mime)
            local f = io.open(tmp_in, "wb")
            if not f then return on_done(nil) end
            f:write(raw)
            f:close()
            src = tmp_in
        end
        local tmp_out = vim.fn.tempname() .. ".png"
        local function finish(data)
            if tmp_in then pcall(os.remove, tmp_in) end
            pcall(os.remove, tmp_out)
            on_done(type(data) == "string" and M.png_dimensions(data) and data or nil)
        end
        local ok = pcall(
            vim.system,
            { "sips", "-s", "format", "png", src, "--out", tmp_out },
            { text = false },
            vim.schedule_wrap(function(res)
                if not res or res.code ~= 0 then return finish(nil) end
                local rf = io.open(tmp_out, "rb")
                if not rf then return finish(nil) end
                local data = rf:read "*a"
                rf:close()
                finish(data)
            end)
        )
        if not ok then finish(nil) end
        return
    end
    if tool == "ffmpeg" then
        local argv = {
            "ffmpeg",
            "-v",
            "error",
            "-i",
            existing_path or "pipe:0",
            "-frames:v",
            "1",
            "-f",
            "image2pipe",
            "-vcodec",
            "png",
            "pipe:1",
        }
        local opts = existing_path and { text = false } or { stdin = raw, text = false }
        local ok = pcall(
            vim.system,
            argv,
            opts,
            vim.schedule_wrap(function(res)
                if res and res.code == 0 and res.stdout and M.png_dimensions(res.stdout) then
                    on_done(res.stdout)
                else
                    on_done(nil)
                end
            end)
        )
        if not ok then on_done(nil) end
        return
    end
    on_done(nil)
end

function M.cover_png_async(raw, tw, th, on_done)
    local w, h = M.png_dimensions(raw)
    if not w or not h then return on_done(nil) end
    local wider = w * th > h * tw
    local crop_w = wider and math.max(1, math.min(w, math.floor(h * tw / th + 0.5))) or w
    local crop_h = wider and h or math.max(1, math.min(h, math.floor(w * th / tw + 0.5)))
    if crop_w == w and crop_h == h and w <= tw and h <= th then return on_done(raw) end
    local tool = M.detect_tool()
    if not tool then return on_done(nil) end
    if tool == "magick" or tool == "convert" then
        local size = ("%dx%d"):format(tw, th)
        local ok = pcall(
            vim.system,
            { tool, "png:-", "-gravity", "center", "-resize", size .. "^", "-extent", size, "png:-" },
            { stdin = raw, text = false },
            vim.schedule_wrap(function(res)
                if res and res.code == 0 and res.stdout and M.png_dimensions(res.stdout) then
                    on_done(res.stdout)
                else
                    on_done(nil)
                end
            end)
        )
        if not ok then on_done(nil) end
        return
    end
    if tool == "sips" then
        local tmp_in = vim.fn.tempname() .. ".png"
        local tmp_out = vim.fn.tempname() .. ".png"
        local f = io.open(tmp_in, "wb")
        if not f then return on_done(nil) end
        f:write(raw)
        f:close()
        local function finish(data)
            pcall(os.remove, tmp_in)
            pcall(os.remove, tmp_out)
            on_done(type(data) == "string" and M.png_dimensions(data) and data or nil)
        end
        local function read_out()
            local rf = io.open(tmp_out, "rb")
            if not rf then return finish(nil) end
            local data = rf:read "*a"
            rf:close()
            finish(data)
        end
        if crop_w > tw or crop_h > th then
            local flag = wider and "--resampleHeight" or "--resampleWidth"
            local val = tostring(wider and th or tw)
            local ok1 = pcall(
                vim.system,
                { "sips", flag, val, tmp_in, "--out", tmp_out },
                { text = false },
                vim.schedule_wrap(function(res1)
                    if not res1 or res1.code ~= 0 then return finish(nil) end
                    local ok2 = pcall(
                        vim.system,
                        { "sips", "-c", tostring(th), tostring(tw), tmp_out },
                        { text = false },
                        vim.schedule_wrap(function(res2)
                            if res2 and res2.code == 0 then
                                read_out()
                            else
                                finish(nil)
                            end
                        end)
                    )
                    if not ok2 then finish(nil) end
                end)
            )
            if not ok1 then finish(nil) end
        else
            local ok = pcall(
                vim.system,
                { "sips", "-c", tostring(crop_h), tostring(crop_w), tmp_in, "--out", tmp_out },
                { text = false },
                vim.schedule_wrap(function(res)
                    if res and res.code == 0 then
                        read_out()
                    else
                        finish(nil)
                    end
                end)
            )
            if not ok then finish(nil) end
        end
        return
    end
    if tool == "ffmpeg" then
        local ok = pcall(
            vim.system,
            {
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
            },
            { stdin = raw, text = false },
            vim.schedule_wrap(function(res)
                if res and res.code == 0 and res.stdout and M.png_dimensions(res.stdout) then
                    on_done(res.stdout)
                else
                    on_done(nil)
                end
            end)
        )
        if not ok then on_done(nil) end
        return
    end
    on_done(nil)
end

local function percent_decode(str)
    return (str:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end))
end

local function unescape_destination(dest)
    return (dest:gsub("\\([%p])", "%1"))
end

function M.resolve_local_path(target, cwd)
    if type(target) ~= "string" then return nil end
    local s = vim.trim(target)
    if s == "" then return nil end
    if s:sub(1, 1) == "<" and s:sub(-1) == ">" then s = vim.trim(s:sub(2, -2)) end
    if s == "" then return nil end
    if s:match "^file://" then
        s = s:gsub("^file://localhost", ""):gsub("^file://", "")
        s = percent_decode(s)
    elseif s:match "^[%a][%w+.-]*://" or s:match "^data:" then
        return nil
    end
    s = s:gsub("[?#].*$", "")
    if s == "" then return nil end
    if s:sub(1, 2) == "~/" or s == "~" then
        s = vim.fn.expand(s)
    elseif not (s:sub(1, 1) == "/" or s:match "^%a:[/\\]") then
        if type(cwd) == "string" and cwd ~= "" then s = vim.fs.joinpath(cwd, s) end
    end
    s = vim.fs.normalize(s)
    local mime = M.mime_for_path(s)
    if not mime then return nil end
    local stat = uv.fs_stat(s)
    if not stat or stat.type ~= "file" or not stat.size or stat.size <= 0 or stat.size > MAX_FILE_BYTES then
        return nil
    end
    return s, mime, stat
end

local function is_escaped(line, pos)
    local count = 0
    local i = pos - 1
    while i >= 1 and line:byte(i) == 92 do
        count = count + 1
        i = i - 1
    end
    return count % 2 == 1
end

local function parse_md_destination(line, open_paren)
    local len = #line
    local i = open_paren + 1
    while i <= len and line:sub(i, i):match "%s" do
        i = i + 1
    end
    if i > len then return nil end
    local dest
    if line:sub(i, i) == "<" then
        local j = i + 1
        while j <= len do
            local ch = line:sub(j, j)
            if ch == ">" and not is_escaped(line, j) then break end
            j = j + 1
        end
        if j > len then return nil end
        dest = unescape_destination(line:sub(i + 1, j - 1))
        i = j + 1
    else
        local depth = 0
        local j = i
        while j <= len do
            local ch = line:sub(j, j)
            if ch == "\\" and j < len then
                j = j + 2
            elseif ch == "(" then
                depth = depth + 1
                j = j + 1
            elseif ch == ")" then
                if depth == 0 then break end
                depth = depth - 1
                j = j + 1
            elseif ch:match "%s" then
                break
            else
                j = j + 1
            end
        end
        if j == i then return nil end
        dest = unescape_destination(line:sub(i, j - 1))
        i = j
    end
    while i <= len and line:sub(i, i):match "%s" do
        i = i + 1
    end
    if i <= len and line:sub(i, i) ~= ")" then
        local quote = line:sub(i, i)
        local close_q = quote == "(" and ")" or ((quote == '"' or quote == "'") and quote or nil)
        if not close_q then return nil end
        i = i + 1
        while i <= len do
            local ch = line:sub(i, i)
            if ch == close_q and not is_escaped(line, i) then
                i = i + 1
                break
            end
            i = i + 1
        end
        while i <= len and line:sub(i, i):match "%s" do
            i = i + 1
        end
    end
    if i > len or line:sub(i, i) ~= ")" then return nil end
    return dest, i
end

local function scan_md_links(line, images_only)
    local results = {}
    local len = #line
    local i = 1
    while i <= len do
        local ch = line:sub(i, i)
        if ch == "`" and not is_escaped(line, i) then
            local ticks = i
            while ticks <= len and line:sub(ticks, ticks) == "`" do
                ticks = ticks + 1
            end
            local count = ticks - i
            local fence = string.rep("`", count)
            local close = line:find(fence, ticks, true)
            if close then
                local after = close + count
                while after <= len and line:sub(after, after) == "`" do
                    after = after + 1
                end
                i = after
            else
                i = ticks
            end
        elseif ((ch == "!" and line:sub(i + 1, i + 1) == "[") or (not images_only and ch == "[")) and not is_escaped(line, i) then
            local is_img = ch == "!"
            local j = is_img and (i + 2) or (i + 1)
            local depth = 1
            while j <= len and depth > 0 do
                local c = line:sub(j, j)
                if c == "\\" and j < len then
                    j = j + 2
                elseif c == "[" then
                    depth = depth + 1
                    j = j + 1
                elseif c == "]" then
                    depth = depth - 1
                    j = j + 1
                else
                    j = j + 1
                end
            end
            if depth == 0 and line:sub(j, j) == "(" then
                local dest, close_pos = parse_md_destination(line, j)
                if dest and close_pos then
                    results[#results + 1] = {
                        first = i,
                        last = close_pos,
                        dest = dest,
                        is_image = is_img,
                    }
                    i = close_pos + 1
                else
                    i = i + 1
                end
            else
                i = i + 1
            end
        else
            i = i + 1
        end
    end
    return results
end

function M.has_markdown_image(text) return type(text) == "string" and text:find("![", 1, true) ~= nil end

function M.extract_line_images(line)
    if type(line) ~= "string" or not line:find("![", 1, true) then return {} end
    local found = scan_md_links(line, true)
    local out = {}
    for _, item in ipairs(found) do
        if item.dest ~= "" then out[#out + 1] = item.dest end
    end
    return out
end

local function trim_token_delimiters(token)
    local s = token:gsub("^[%(%[%{<\"'`]+", "")
    s = s:gsub("[%)%]%}>\"'`,;:%.]+$", "")
    return s
end

function M.path_at_cursor(line, col0, cwd)
    if type(line) ~= "string" or line == "" then return nil end
    local col = math.max(1, math.min(#line, (col0 or 0) + 1))

    for _, item in ipairs(scan_md_links(line, false)) do
        if col >= item.first and col <= item.last then
            local resolved, mime, stat = M.resolve_local_path(item.dest, cwd)
            if resolved then return resolved, mime, stat end
        end
    end

    for _, delim in ipairs { "`", '"', "'" } do
        local pos = 1
        while pos <= #line do
            local s = line:find(delim, pos, true)
            if not s then break end
            local e = line:find(delim, s + 1, true)
            if not e then break end
            if col >= s and col <= e then
                local inner = line:sub(s + 1, e - 1)
                local resolved, mime, stat = M.resolve_local_path(inner, cwd)
                if resolved then return resolved, mime, stat end
            end
            pos = e + 1
        end
    end

    local s, e = col, col
    while s > 1 and not line:sub(s - 1, s - 1):match "%s" do
        s = s - 1
    end
    while e < #line and not line:sub(e + 1, e + 1):match "%s" do
        e = e + 1
    end
    local token = trim_token_delimiters(line:sub(s, e))
    if token ~= "" then
        local resolved, mime, stat = M.resolve_local_path(token, cwd)
        if resolved then return resolved, mime, stat end
    end
    return nil
end

function M.new_file_cache()
    local sources = {}
    local slots = {}
    local cache = {}

    local function load_source(resolved, mime, stat)
        local sec = stat.mtime and stat.mtime.sec or 0
        local nsec = stat.mtime and stat.mtime.nsec or 0
        local src = sources[resolved]
        if src and src.sec == sec and src.nsec == nsec and src.size == stat.size then return src end
        local f = io.open(resolved, "rb")
        if not f then
            sources[resolved] = nil
            return nil
        end
        local raw = f:read "*a"
        f:close()
        if not raw or raw == "" then
            sources[resolved] = nil
            return nil
        end
        src = {
            sec = sec,
            nsec = nsec,
            size = stat.size,
            mime = mime,
            raw = raw,
            bytes = #raw,
            path = resolved,
        }
        sources[resolved] = src
        return src
    end

    function cache.get(target, cwd, drop_fn, slot_key)
        local resolved, mime, stat = M.resolve_local_path(target, cwd)
        if not resolved or not stat then return nil end
        local src = load_source(resolved, mime, stat)
        if not src then return nil end
        local key = tostring(slot_key or "__default__") .. "\0" .. resolved
        local entry = slots[key]
        if entry and entry.src == src then
            if src._png_raw and not entry.att._png_raw then entry.att._png_raw = src._png_raw end
            if src._dims ~= nil and entry.att._dims == nil then entry.att._dims = src._dims end
            return entry.att
        end
        if entry and drop_fn then drop_fn(entry.att) end
        local att = {
            mime = src.mime,
            raw = src.raw,
            bytes = src.bytes,
            path = src.path,
            thumbnail = false,
            _source = src,
            _png_raw = src._png_raw,
            _dims = src._dims,
        }
        slots[key] = { src = src, att = att }
        return att
    end

    function cache.clear(drop_fn)
        for k, entry in pairs(slots) do
            if drop_fn then drop_fn(entry.att) end
            slots[k] = nil
        end
        for k in pairs(sources) do
            sources[k] = nil
        end
    end

    return cache
end

return M
