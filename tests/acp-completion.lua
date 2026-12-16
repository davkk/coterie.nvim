-- Run from the repo root: nvim --headless -u NONE -l tests/acp-completion.lua
vim.opt.rtp:prepend "."

local jobs = {}
local prompt

vim.fn.jobstart = function(_, opts)
    jobs[#jobs + 1] = opts.on_stdout
    return #jobs
end
local function rpc(job, message) jobs[job](job, { vim.json.encode(message), "" }) end

local function update(job, fields)
    rpc(job, { method = "session/update", params = { sessionId = "test", update = fields } })
end

local function text(job, kind, value) update(job, { sessionUpdate = kind, content = { type = "text", text = value } }) end

vim.fn.chansend = function(job, data)
    local request = vim.json.decode(data)
    if request.method == "session/prompt" then
        assert(job == 1)
        prompt = request
    else
        vim.schedule(function()
            local result = {}
            if request.method == "initialize" then
                result.agentCapabilities = { loadSession = true }
            elseif request.method == "session/new" then
                result.sessionId = "test"
            else
                error("Unexpected request: " .. request.method)
            end
            rpc(job, { id = request.id, result = result })
        end)
    end
    return #data
end

vim.cmd.runtime "plugin/acp.lua"
assert(vim.fn.exists ":AcpStart" == 2)
assert(#vim.fn.getcompletion("AcpResume test", "cmdline") == 0)
assert(#vim.fn.getcompletion("AcpModel test", "cmdline") == 0)
assert(not package.loaded.acp and #jobs == 0)
vim.cmd "AcpStart mock-agent acp"
local acp = assert(package.loaded.acp)
assert(vim.wait(1000, function() return acp.info().status == "ready" end))
assert(acp.ask "Run a task\n\n> Literal quote")
update(1, { sessionUpdate = "tool_call", toolCallId = "test-tool", kind = "execute", title = "sleep" })
text(1, "agent_message_chunk", "Started")
text(1, "agent_message_chunk", ".")
text(1, "agent_thought_chunk", "Thinking about completion")
text(1, "agent_message_chunk", "Follow-up.")
acp.render()
local buf = acp.buffer()
vim.api.nvim_set_current_buf(buf)
vim.api.nvim_win_set_cursor(0, { vim.api.nvim_buf_line_count(buf), 0 })
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
vim.api.nvim_set_current_line "Unsent draft"
rpc(1, { id = prompt.id, result = { stopReason = "end_turn" } })
text(1, "agent_message_chunk", "Later reply.")
text(
    1,
    "user_message_chunk",
    table.concat({
        "<system_notification>",
        "The following task has finished.",
        "<task>",
        "kind: shell",
        "status: success",
        "title: Test task",
        "</task>",
        "</system_notification>",
    }, "\n")
)
text(1, "agent_message_chunk", "Completed.")

local function lines()
    local buf = acp.buffer()
    return buf and vim.api.nvim_buf_get_lines(buf, 0, -1, false) or {}
end
local comment = "<!-- Background shell finished (success) · Test task -->"
assert(vim.wait(1000, function() return vim.list_contains(lines(), comment) end), vim.inspect(lines()))
local row = vim.fn.index(lines(), comment)
assert(
    vim.deep_equal(vim.list_slice(lines(), row - 5, row + 3), {
        "Started.",
        "",
        "Follow-up.",
        "",
        "Later reply.",
        "",
        comment,
        "",
        "Completed.",
    }),
    vim.inspect(lines())
)
local first = vim.fn.index(lines(), "Run a task") + 1
assert(first > 0 and vim.deep_equal(vim.list_slice(lines(), first, first + 2), {
    "Run a task",
    "",
    "> Literal quote",
}))
assert(lines()[#lines()] == "Unsent draft")
assert(acp.info().status == "ready" and #jobs == 1)
