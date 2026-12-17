local M = {}

local show_edit_diffs = false

function M.show_edit_diffs()
    return show_edit_diffs
end

function M.set_show_edit_diffs(value)
    if value == nil then
        show_edit_diffs = not show_edit_diffs
    else
        show_edit_diffs = value and true or false
    end
    return show_edit_diffs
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

function M.configured_harnesses()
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
                list[#list + 1] = {
                    name = name,
                    cmd = cmd,
                    client_meta = type(spec.client_meta) == "table" and spec.client_meta or nil,
                }
            end
        end
    end
    return list
end

function M.harness_command(name)
    if type(name) ~= "string" then return nil end
    for _, harness in ipairs(M.configured_harnesses()) do
        if harness.name == name then return vim.deepcopy(harness.cmd) end
    end
end

function M.harness_client_meta(name, cmd)
    local match
    for _, harness in ipairs(M.configured_harnesses()) do
        if harness.name == name then return harness.client_meta end
        if not name and vim.deep_equal(harness.cmd, cmd) then
            if match then return nil end
            match = harness
        end
    end
    return match and match.client_meta
end

function M.normalize_cwd(path)
    if not path or path == "" then return vim.fn.getcwd() end
    local abs = vim.fn.fnamemodify(path, ":p")
    if #abs > 1 then abs = abs:gsub("/+$", "") end
    return abs
end

return M
