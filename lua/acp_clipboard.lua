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

local function capture(cmd)
    if vim.fn.executable(cmd[1]) ~= 1 then return nil end
    local ok, result = pcall(function() return vim.system(cmd, { timeout = 5000 }):wait() end)
    if ok and result.code == 0 and result.stdout ~= "" then return result.stdout end
end

local function capture_png(cmd)
    local encoded = capture(cmd)
    if not encoded then return nil end
    local ok, data = pcall(vim.base64.decode, vim.trim(encoded))
    if ok and data:sub(1, 8) == "\137PNG\r\n\26\n" then return "image/png", data end
end

local function read_windows()
    local shell = vim.fn.executable "powershell.exe" == 1 and "powershell.exe" or "pwsh"
    return capture_png { shell, "-NoProfile", "-NonInteractive", "-STA", "-Command", windows_image }
end

function M.read()
    local os = (vim.uv or vim.loop).os_uname()
    if os.sysname == "Darwin" then
        return capture_png { "/usr/bin/osascript", "-l", "JavaScript", "-e", macos_image }
    end
    if os.sysname == "Windows_NT" then return read_windows() end

    local types = capture { "wl-paste", "--list-types" }
    if types then
        local available = {}
        for mime in types:gmatch "%S+" do
            available[mime] = true
        end
        for _, mime in ipairs(mime_order) do
            if available[mime] then
                local data = capture { "wl-paste", "--no-newline", "--type", mime }
                if data then return mime, data end
            end
        end
    end
    local data = capture { "xclip", "-selection", "clipboard", "-t", "image/png", "-o" }
    if data then return "image/png", data end
    if os.sysname == "Linux" and os.release:lower():find("microsoft", 1, true) then return read_windows() end
end

return M
