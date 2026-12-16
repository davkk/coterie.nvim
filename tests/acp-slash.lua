-- Run from the repo root: nvim --headless -u NONE -c 'luafile tests/acp-slash.lua'
vim.opt.rtp:prepend "."
vim.o.autocomplete = true
vim.o.completeopt = "menuone,noselect"

local acp = require "acp"
local receive, prompt
local function reply(message) receive(1, { vim.json.encode(message), "" }) end
local function advertise(commands)
    reply {
        method = "session/update",
        params = {
            sessionId = "test",
            update = {
                sessionUpdate = "available_commands_update",
                availableCommands = commands,
            },
        },
    }
end

vim.fn.jobstart = function(_, opts)
    receive = opts.on_stdout
    return 1
end
vim.fn.chansend = function(_, data)
    local request = vim.json.decode(data)
    if request.method == "session/prompt" then
        prompt = request.params.prompt
    else
        local result = request.method == "session/new"
                and {
                    sessionId = "test",
                    availableCommands = { { name = "initial", description = "Initial command" } },
                }
            or {}
        vim.schedule(function() reply { id = request.id, result = result } end)
    end
    return #data
end

local function items() return vim.fn.complete_info({ "matches" }).matches end
local function keys(keys)
    vim.api.nvim_input(keys)
    coroutine.yield()
end

local function expect_match(word)
    local matches = items()
    assert(vim.fn.pumvisible() == 1 and #matches == 1 and matches[1].word == word, vim.inspect(matches))
    return matches[1]
end

acp.open { cmd = { "mock-agent", "acp" }, show = false, mcp_servers = {} }
assert(vim.wait(1000, function() return acp.info().status == "ready" end))
acp.render()
vim.api.nvim_set_current_buf(acp.buffer())
assert(vim.go.autocomplete and not vim.bo.autocomplete)

local run = coroutine.create(function()
    keys "Gi/"
    assert(vim.fn.pumvisible() == 0)
    keys "<C-n>"
    expect_match "/initial"
    keys "<C-e><Esc>"

    advertise {
        { name = "review-pr", description = "Review a pull request", input = { hint = "PR number" } },
        { name = "rewind", description = "Rewind a turn" },
        { name = "review-config", type = "_extension" },
    }
    keys "GA<C-u>/re<C-n>"
    local matches = items()
    assert(#matches == 2 and matches[1].word == "/review-pr" and matches[2].word == "/rewind")
    keys "<C-n><C-n><C-y>"
    assert(vim.api.nvim_get_current_line() == "/rewind")

    keys "<Esc>GA<C-u>/rev"
    assert(vim.api.nvim_get_current_line() == "/rev", vim.api.nvim_get_current_line())
    assert(vim.fn.pumvisible() == 0)
    keys "<C-n>"
    assert(expect_match("/review-pr").menu == "PR number")
    keys "<CR>"
    assert(not prompt and vim.api.nvim_get_current_line() == "/review-pr")

    keys " 42 using /rew<C-n>"
    expect_match "/rewind"
    keys "<CR>"
    assert(vim.api.nvim_get_current_line() == "/review-pr 42 using /rewind")

    vim.o.completeopt = "menuone,noinsert,fuzzy"
    keys "<C-j>or /r-pr"
    assert(vim.fn.pumvisible() == 0)
    keys "<C-n>"
    expect_match "/review-pr"
    keys "<CR><CR>"
    local want = "/review-pr 42 using /rewind\nor /review-pr"
    assert(prompt and prompt[1].text == want, vim.inspect(prompt))

    advertise {}
    keys "<Esc>Gi/rev<C-n>"
    assert(vim.api.nvim_get_current_line() == "/rev")
    assert(#items() == 0 and vim.fn.pumvisible() == 0)
end)

local function step()
    local ok, err = coroutine.resume(run)
    if not ok then
        vim.api.nvim_err_writeln(debug.traceback(run, err))
        vim.cmd.cquit(1)
    elseif coroutine.status(run) == "dead" then
        vim.cmd "qa!"
    else
        vim.defer_fn(step, 100)
    end
end
vim.schedule(step)
