#!/usr/bin/env lua
-- Repository-specific lint rules for Coterie.
-- Run from the repository root: lua scripts/lint.lua [paths...]

local MAX_CLASS_FIELDS = 64

-- Single-command lint entry point: Luacheck plus the repository rules below.
local PATHS = { "lua", "plugin" }
local LUACHECK = os.getenv "LUACHECK" or "luacheck"

-- Harness names must not leak into the plugin. Unambiguous names are matched
-- anywhere; ambiguous words such as "cursor" and "pi" are matched only as
-- quoted string literals.
local HARNESS_WORDS = {
    "opencode",
    "claude",
    "codex",
    "auggie",
    "gemini",
    "aider",
    "goose",
    "pi-acp",
    "agentclientprotocol",
    "copilot",
}

local HARNESS_STRINGS = {
    "cursor",
    "pi",
    "zed",
    "amp",
    "cline",
    "qwen",
    "crush",
    "kilo",
}

local function shell_quote(value)
    return "'" .. value:gsub("'", "'\\''") .. "'"
end

local function run(command)
    local ok, _, code = os.execute(command)
    if type(ok) == "number" then return ok == 0 end
    return ok == true and (code == nil or code == 0)
end

local function list_files(paths)
    local parts = { "find" }
    for _, path in ipairs(paths) do
        parts[#parts + 1] = shell_quote(path)
    end
    parts[#parts + 1] = "-type f -name '*.lua' -print"
    local pipe = assert(io.popen(table.concat(parts, " ")))
    local files = {}
    for file in pipe:lines() do
        files[#files + 1] = file
    end
    pipe:close()
    table.sort(files)
    return files
end

local function read_lines(path)
    local file = assert(io.open(path, "r"))
    local lines = {}
    for line in file:lines() do
        lines[#lines + 1] = line
    end
    file:close()
    return lines
end

local function escape_pattern(value)
    return (value:gsub("([^%w])", "%%%1"))
end

local function check_harness_names(path, lines, report)
    for line_number, line in ipairs(lines) do
        local lower = line:lower()
        for _, name in ipairs(HARNESS_WORDS) do
            if lower:find(name, 1, true) then
                report(path, line_number, ("harness name %q"):format(name))
            end
        end
        for _, name in ipairs(HARNESS_STRINGS) do
            local pattern = "[\"']" .. escape_pattern(name) .. "[\"']"
            if lower:find(pattern) then
                report(path, line_number, ("harness name %q"):format(name))
            end
        end
    end
end

local function check_class_fields(path, lines, report)
    local class_name
    local class_line
    local field_count = 0
    local function flush()
        if class_name and field_count > MAX_CLASS_FIELDS then
            report(
                path,
                class_line,
                ("class %s has %d fields (max %d)"):format(class_name, field_count, MAX_CLASS_FIELDS)
            )
        end
        class_name, class_line, field_count = nil, nil, 0
    end
    for line_number, line in ipairs(lines) do
        local name = line:match "^%s*%-%-%-@class%s+([%w_%.%-]+)"
        if name then
            flush()
            class_name, class_line, field_count = name, line_number, 0
        elseif class_name then
            if line:match "^%s*%-%-%-@field%s+" then
                field_count = field_count + 1
            else
                flush()
            end
        end
    end
    flush()
end

local luacheck_ok = run(LUACHECK .. " lua plugin")

local violations = {}
local function report(path, line, message)
    violations[#violations + 1] = {
        path = path,
        line = line,
        message = message,
    }
end

for _, path in ipairs(list_files(PATHS)) do
    local lines = read_lines(path)
    check_harness_names(path, lines, report)
    check_class_fields(path, lines, report)
end

table.sort(violations, function(a, b)
    if a.path ~= b.path then return a.path < b.path end
    if a.line ~= b.line then return a.line < b.line end
    return a.message < b.message
end)

for _, violation in ipairs(violations) do
    io.stderr:write(("%s:%d: %s\n"):format(violation.path, violation.line, violation.message))
end

if not luacheck_ok or #violations > 0 then
    os.exit(1)
end
