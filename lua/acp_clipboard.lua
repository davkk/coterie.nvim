local M = {}

local macos_image = [[
ObjC.import('AppKit');
function run() {
    const board = $.NSPasteboard.generalPasteboard;
    let data = board.dataForType('public.png');
    if (data.isNil()) {
        const image = $.NSImage.alloc.initWithPasteboard(board);
        if (image.isNil()) return '';
        const bitmap = $.NSBitmapImageRep.imageRepWithData(image.TIFFRepresentation);
        if (bitmap.isNil()) return '';
        data = bitmap.representationUsingTypeProperties($.NSBitmapImageFileTypePNG, $.NSDictionary.dictionary);
    }
    return data.isNil() ? '' : ObjC.unwrap(data.base64EncodedStringWithOptions(0));
}
]]

local windows_image = [[
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
$image = [System.Windows.Forms.Clipboard]::GetImage()
if ($null -eq $image) { exit 0 }
$stream = New-Object System.IO.MemoryStream
try {
    $image.Save($stream, [System.Drawing.Imaging.ImageFormat]::Png)
    [Console]::Write([Convert]::ToBase64String($stream.ToArray()))
} finally {
    $stream.Dispose()
    $image.Dispose()
}
]]

local mime_order = { "image/png", "image/jpeg", "image/webp", "image/gif" }

local image_magic = {
    ["image/png"] = function(data) return data:sub(1, 8) == "\137PNG\r\n\26\n" end,
    ["image/jpeg"] = function(data) return data:sub(1, 3) == "\255\216\255" end,
    ["image/gif"] = function(data)
        local head = data:sub(1, 6)
        return head == "GIF87a" or head == "GIF89a"
    end,
    ["image/webp"] = function(data) return data:sub(1, 4) == "RIFF" and data:sub(9, 12) == "WEBP" end,
}

local function valid_image(mime, data)
    if type(mime) ~= "string" or type(data) ~= "string" or data == "" then return false end
    local check = image_magic[mime]
    return check ~= nil and check(data)
end

local function detect_image(data)
    if type(data) ~= "string" or data == "" then return nil end
    for _, mime in ipairs(mime_order) do
        if image_magic[mime](data) then return mime, data end
    end
end

local function capture(cmd)
    if type(cmd) ~= "table" or #cmd == 0 or vim.fn.executable(cmd[1]) ~= 1 then return nil end
    local ok, result = pcall(function() return vim.system(cmd, { timeout = 5000 }):wait() end)
    if ok and result.code == 0 and result.stdout ~= "" then return result.stdout end
end

local function capture_png(cmd)
    local encoded = capture(cmd)
    if not encoded then return nil end
    local ok, data = pcall(vim.base64.decode, vim.trim(encoded))
    if ok and valid_image("image/png", data) then return "image/png", data end
end

local function read_windows()
    local shell = vim.fn.executable "powershell.exe" == 1 and "powershell.exe" or "pwsh"
    return capture_png { shell, "-NoProfile", "-NonInteractive", "-STA", "-Command", windows_image }
end

local function read_wl(exe, primary)
    local list = { exe, "--list-types" }
    if primary then list[#list + 1] = "--primary" end
    local types = capture(list)
    if not types then return nil end
    local available = {}
    for mime in types:gmatch "%S+" do
        available[mime] = true
    end
    for _, mime in ipairs(mime_order) do
        if available[mime] then
            local cmd = { exe, "--no-newline", "--type", mime }
            if primary then cmd[#cmd + 1] = "--primary" end
            local data = capture(cmd)
            if valid_image(mime, data) then return mime, data end
        end
    end
end

local function read_xclip(exe, selection)
    local sel = selection or "clipboard"
    for _, mime in ipairs(mime_order) do
        local data = capture { exe, "-selection", sel, "-t", mime, "-o" }
        if valid_image(mime, data) then return mime, data end
    end
end

local function find_program(cmd)
    for _, part in ipairs(type(cmd) == "table" and cmd or {}) do
        if type(part) == "string" then
            local base = vim.fs.basename(part)
            if base == "wl-paste" or base == "xclip" then return base, part end
        end
    end
end

local function configured_reader()
    local raw = vim.g.clipboard
    if type(raw) == "string" then
        if raw == "wl-copy" then
            return function() return read_wl("wl-paste", false) end
        end
        if raw == "xclip" then
            return function() return read_xclip("xclip", "clipboard") end
        end
        return nil
    end
    if type(raw) ~= "table" or type(raw.paste) ~= "table" then return nil end
    local cmd = raw.paste["+"] or raw.paste["*"]
    if type(cmd) == "string" then cmd = vim.split(cmd, "%s+", { trimempty = true }) end
    if type(cmd) ~= "table" then return nil end
    local program, exe = find_program(cmd)
    if program == "wl-paste" then
        local primary = vim.list_contains(cmd, "--primary")
        return function() return read_wl(exe or "wl-paste", primary) end
    end
    if program == "xclip" then
        local selection = "clipboard"
        for i, part in ipairs(cmd) do
            if part == "-selection" and cmd[i + 1] then
                selection = cmd[i + 1]
                break
            end
        end
        return function() return read_xclip(exe or "xclip", selection) end
    end
    return nil
end

local function custom_reader()
    local reader = vim.g.acp_clipboard_image
    if reader == false then return false end
    if reader == nil then return nil end
    if type(reader) == "function" then
        local ok, mime, data = pcall(reader)
        if ok then
            if type(mime) == "string" and data == nil then
                local detected, detected_data = detect_image(mime)
                if detected then return detected, detected_data end
            elseif valid_image(mime, data) then
                return mime, data
            end
        end
        return nil
    end
    if type(reader) == "string" and reader ~= "" then reader = vim.split(reader, "%s+", { trimempty = true }) end
    if type(reader) == "table" then
        local data = capture(reader)
        local mime, image = detect_image(data)
        if mime then return mime, image end
    end
    return nil
end

function M.read()
    local custom_mime, custom_data = custom_reader()
    if custom_mime == false then return nil end
    if custom_mime then return custom_mime, custom_data end

    local os = (vim.uv or vim.loop).os_uname()
    if not os then return nil end
    if os.sysname == "Darwin" then
        return capture_png { "/usr/bin/osascript", "-l", "JavaScript", "-e", macos_image }
    end
    if os.sysname == "Windows_NT" then return read_windows() end

    local configured = configured_reader()
    if configured then
        local mime, data = configured()
        if valid_image(mime, data) then return mime, data end
    end

    local function try_defaults()
        if vim.env.WAYLAND_DISPLAY or vim.fn.executable "wl-paste" == 1 then
            local mime, data = read_wl("wl-paste", false)
            if mime then return mime, data end
        end
        if vim.env.DISPLAY or vim.fn.executable "xclip" == 1 then
            local mime, data = read_xclip("xclip", "clipboard")
            if mime then return mime, data end
        end
        if os.sysname == "Linux" and os.release:lower():find("microsoft", 1, true) then return read_windows() end
    end
    return try_defaults()
end

return M
