local M = {}

---@alias Coterie.Verbosity "low" | "medium" | "high"
---@class Coterie.RewindGroup
---@field prompts integer[] Indices in ctx.prompts sent in one prompt request.
---@field parts string[] Text content parts sent in order.

---@class Coterie.RewindMessage
---@field id string
---@field text? string

---@class Coterie.RewindContext
---@field cmd string[]
---@field cwd string
---@field harness? string
---@field session_id string
---@field prompts string[]
---@field groups Coterie.RewindGroup[]
---@field ordinal integer
---@field match_history fun(messages: Coterie.RewindMessage[], join?: string): string?, string?
---@alias Coterie.RewindHook fun(ctx: Coterie.RewindContext, done: fun(err?: string))
---@alias Coterie.SubagentToolCallId fun(update: table): string?
---@alias Coterie.SubagentToolCallIdConfig Coterie.SubagentToolCallId|string[]
---@alias Coterie.SessionListFilter fun(item: table): boolean
---@alias Coterie.HarnessConfig
--- | string
--- | string[]
--- | { cmd: string|string[], protocol_version?: 1|2, client_meta?: table, subagent_tool_call_id?: Coterie.SubagentToolCallIdConfig, subagent_tool_id_path?: string[], session_list_filter?: Coterie.SessionListFilter, rewind?: Coterie.RewindHook, env?: table<string, string>, guide_via_env?: boolean }

---@class Coterie.Harness
---@field name string
---@field cmd string[]
---@field protocol_version 1|2
---@field client_meta? table
---@field subagent_tool_call_id? Coterie.SubagentToolCallIdConfig
---@field session_list_filter? Coterie.SessionListFilter
---@field rewind? Coterie.RewindHook
---@field env? table<string, string>
---@field guide_via_env boolean

---@type Coterie.Verbosity[]
M.verbosity_levels = { "low", "medium", "high" }

local path = vim.fs.joinpath(vim.fn.stdpath "state", "acp-settings.json")

local function load_settings()
    local file = io.open(path, "r")
    if not file then return {} end
    local data = file:read "*a"
    file:close()
    local ok, settings = pcall(vim.json.decode, data)
    if not ok or type(settings) ~= "table" or vim.islist(settings) then return {} end
    return settings
end

local settings = load_settings()

local function save_setting(key, value)
    settings[key] = value
    local ok, err = pcall(function()
        local saved = load_settings()
        saved[key] = value
        ---@diagnostic disable-next-line: param-type-mismatch -- :help mkdir() takes numeric permission bits (0700).
        vim.fn.mkdir(vim.fs.dirname(path), "p", 448)
        require("acp.history").write_file(path .. ".tmp-XXXXXX", vim.json.encode(saved), path)
    end)
    if not ok then vim.notify("ACP: could not save " .. key .. ": " .. tostring(err), vim.log.levels.WARN) end
    return value
end

---@return Coterie.Verbosity
function M.verbosity()
    return vim.list_contains(M.verbosity_levels, settings.verbosity) and settings.verbosity or "medium"
end

---@param value string
---@return Coterie.Verbosity?
function M.set_verbosity(value)
    if not vim.list_contains(M.verbosity_levels, value) then return nil end
    return save_setting("verbosity", value)
end

function M.show_edit_diffs() return settings.show_diffs == true end

---@param value? boolean Toggle when omitted.
---@return boolean
function M.set_show_edit_diffs(value)
    if value == nil then value = not M.show_edit_diffs() end
    return save_setting("show_diffs", not not value)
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

local function normalize_harness_env(env)
    if type(env) ~= "table" then return nil end
    local out = {}
    for name, value in pairs(env) do
        if type(name) == "string" and name ~= "" and type(value) == "string" then out[name] = value end
    end
    return next(out) ~= nil and out or nil
end

---@param value any
---@return Coterie.SubagentToolCallIdConfig?
local function normalize_subagent_tool_call_id(value)
    if type(value) == "function" then return value end
    if type(value) ~= "table" then return nil end
    local keys = {}
    for _, key in ipairs(value) do
        if type(key) ~= "string" then return nil end
        keys[#keys + 1] = key
    end
    return #keys > 0 and keys or nil
end

---@return Coterie.Harness[]
function M.configured_harnesses()
    ---@type table<string, Coterie.HarnessConfig>?
    local raw = vim.g.coterie
    local list = {}
    if type(raw) ~= "table" then return list end
    local names = vim.tbl_keys(raw)
    table.sort(names)
    for _, name in ipairs(names) do
        if type(name) == "string" and name ~= "" then
            local entry = raw[name]
            local spec = type(entry) == "table" and entry.cmd ~= nil and entry or { cmd = entry }
            local cmd = normalize_harness_cmd(spec.cmd)
            if cmd then
                local tool_call_id = spec.subagent_tool_call_id
                if tool_call_id == nil then tool_call_id = spec.subagent_tool_id_path end
                list[#list + 1] = {
                    name = name,
                    cmd = cmd,
                    protocol_version = spec.protocol_version or 1,
                    client_meta = type(spec.client_meta) == "table" and spec.client_meta or nil,
                    subagent_tool_call_id = normalize_subagent_tool_call_id(tool_call_id),
                    session_list_filter = type(spec.session_list_filter) == "function" and spec.session_list_filter
                        or nil,
                    rewind = type(spec.rewind) == "function" and spec.rewind or nil,
                    env = normalize_harness_env(spec.env),
                    guide_via_env = spec.guide_via_env == true,
                }
            end
        end
    end
    return list
end

---@param name string
---@return string[]?
function M.harness_command(name)
    if type(name) ~= "string" then return nil end
    for _, harness in ipairs(M.configured_harnesses()) do
        if harness.name == name then return vim.deepcopy(harness.cmd) end
    end
end

---@param name string?
---@param cmd string[]
---@return Coterie.Harness?
function M.find_harness(name, cmd)
    local match
    for _, harness in ipairs(M.configured_harnesses()) do
        if harness.name == name then return harness end
        if not name and vim.deep_equal(harness.cmd, cmd) then
            if match then return nil end
            match = harness
        end
    end
    return match
end

---@param name string?
---@param cmd string[]
---@return Coterie.RewindHook?
function M.harness_rewind(name, cmd)
    local harness = M.find_harness(name, cmd)
    return harness and harness.rewind
end

---@param cwd? string
---@return string
function M.normalize_cwd(cwd)
    if not cwd or cwd == "" then return vim.fn.getcwd() end
    local abs = vim.fn.fnamemodify(cwd, ":p")
    if #abs > 1 then abs = abs:gsub("/+$", "") end
    return abs
end

return M
