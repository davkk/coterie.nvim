-- Run from the repo root: nvim --headless -u NONE -l tests/acp-model.lua
vim.opt.rtp:prepend "."
vim.o.showmode = false
vim.o.wildoptions = "pum,tagfile,fuzzy"

local acp = require "acp"
local api = vim.api
local receive
local changes = {}
local model = {
    id = "model",
    category = "model",
    name = "Model",
    type = "select",
    currentValue = "provider/gpt-6.2-sol",
    options = {
        { value = "provider/gpt-6.2-sol", name = "GPT 6.2 Sol", description = "Default model" },
        {
            group = "Anthropic",
            options = {
                { value = "provider/anthropic-48", name = "Claude Opus 4.8" },
            },
        },
    },
}
for i = 3, 12 do
    model.options[i] = { value = "other-" .. i }
end

local thinking = {
    id = "thinking",
    category = "thought_level",
    type = "boolean",
    currentValue = true,
}
local effort = {
    id = "effort",
    category = "thought_level",
    name = "Effort",
    type = "select",
    currentValue = "medium",
    options = { { value = "medium" }, { value = "high" }, { value = "max" } },
}
local function config_options()
    if model.currentValue ~= "provider/anthropic-48" then return { model } end
    return { model, thinking, effort }
end

vim.fn.jobstart = function(_, opts)
    receive = opts.on_stdout
    return 1
end
vim.fn.chansend = function(_, data)
    local request = vim.json.decode(data)
    local result = {}
    if request.method == "initialize" then
        assert(vim.deep_equal(request.params.clientCapabilities, vim.empty_dict()))
    elseif request.method == "session/new" then
        result = { sessionId = "test", configOptions = config_options() }
    elseif request.method == "session/set_config_option" then
        changes[#changes + 1] = request.params
        local option = ({ model = model, thinking = thinking, effort = effort })[request.params.configId]
        option.currentValue = request.params.value
        result = { configOptions = config_options() }
    end
    if request.id then
        vim.schedule(function() receive(1, { vim.json.encode { id = request.id, result = result }, "" }) end)
    end
    return #data
end

local function expect(want, got)
    assert(vim.deep_equal(want, got), "expected " .. vim.inspect(want) .. ", got " .. vim.inspect(got))
end
local function keys(text) api.nvim_feedkeys(api.nvim_replace_termcodes(text, true, false, true), "xt!", false) end
local function picker_lines()
    local ns = api.nvim_get_namespaces().acp_model_picker
    local marks = api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true })
    if #marks == 0 then return {} end
    return vim.tbl_map(function(line) return line[1][1] end, marks[1][4].virt_lines)
end

vim.cmd.runtime "plugin/acp.lua"
acp.start { show = false, mcp_servers = {} }
assert(vim.wait(1000, function() return acp.info().status == "ready" end))
acp.render()
api.nvim_set_current_buf(acp.buffer())
local origin = api.nvim_get_current_win()

expect({ "provider/anthropic-48" }, vim.fn.getcompletion("AcpModel cop48", "cmdline"))
expect({ "provider/gpt-6.2-sol" }, vim.fn.getcompletion("AcpModel prg62", "cmdline"))

keys ":AcpModel<CR>"
expect("› GPT 6.2 Sol — Default model (current)", picker_lines()[1])
keys "<Up>"
expect("› other-12", picker_lines()[#picker_lines()])
keys "xyz"
assert(vim.wait(1000, function() return picker_lines()[1] == "  No matching models" end), vim.inspect(picker_lines()))
keys "<CR>"
expect(0, #changes)
keys "<C-u>cop48"
assert(
    vim.wait(1000, function() return #picker_lines() == 1 and picker_lines()[1] == "› Claude Opus 4.8" end),
    vim.inspect(picker_lines())
)
keys "<CR>"
expect(origin, api.nvim_get_current_win())
expect({ { sessionId = "test", configId = "model", value = "provider/anthropic-48" } }, changes)

vim.cmd.AcpModel()
keys "<Esc>"
expect(origin, api.nvim_get_current_win())
expect(1, #changes)

vim.cmd "AcpModel GPT 6.2 Sol"
expect("provider/gpt-6.2-sol", changes[2].value)

vim.cmd "AcpModel Claude Opus 4.8"
assert(
    vim.wait(1000, function() return #vim.fn.getcompletion("AcpReasoning m", "cmdline") == 2 end),
    "agent-advertised effort should be available after selecting the model"
)
expect({ "medium", "max" }, vim.fn.getcompletion("AcpReasoning m", "cmdline"))
vim.cmd "AcpReasoning high"
expect({ sessionId = "test", configId = "effort", value = "high" }, changes[4])
keys "<C-t>"
expect({ sessionId = "test", configId = "effort", value = "max" }, changes[5])
