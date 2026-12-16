-- Run from the repo root: nvim --headless -u NONE -l tests/acp-buffer.lua
vim.opt.rtp:prepend "."
vim.g.acp_history_file = vim.fn.tempname() .. "-acp-history.json"

local acp = require "acp"
local api = vim.api
local receive
local prompts = {}
local resumed
local agent_capabilities = { promptCapabilities = { image = true }, sessionCapabilities = { resume = {} } }
vim.fn.jobstart = function(_, opts)
    receive = opts.on_stdout
    return 1
end
local function rpc(message) receive(1, { vim.json.encode(message), "" }) end
local function update(fields)
    rpc { method = "session/update", params = { sessionId = acp.info().session_id, update = fields } }
end
local function chunk(text) update { sessionUpdate = "agent_message_chunk", content = { type = "text", text = text } } end
vim.fn.chansend = function(_, data)
    local request = vim.json.decode(data)
    if request.method == "session/prompt" then
        prompts[#prompts + 1] = request
    else
        if request.method == "session/resume" then resumed = request.params.sessionId end
        vim.schedule(function()
            local result = request.method == "initialize"
                    and { agentCapabilities = agent_capabilities, agentInfo = { name = "Test harness", version = "1" } }
                or { sessionId = resumed or "test" }
            rpc { id = request.id, result = result }
        end)
    end
    return #data
end

local function lines() return api.nvim_buf_get_lines(0, 0, -1, false) end
local function row(text, from)
    local transcript = lines()
    for i = from or 1, #transcript do
        if transcript[i] == text then return i end
    end
end
local function user_row(text)
    local transcript = lines()
    local ns = api.nvim_get_namespaces().acp_user
    for _, mark in ipairs(api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true })) do
        if transcript[mark[2] + 1] == text and mark[4].line_hl_group == "AcpUser" then return mark[2] + 1 end
    end
end
local function keys(text)
    api.nvim_feedkeys(api.nvim_replace_termcodes(text, true, false, true), "mx", false)
    vim.bo.undolevels = vim.bo.undolevels
end
local function move(text)
    local target = type(text) == "number" and text or row(text)
    api.nvim_win_set_cursor(0, { assert(target, vim.inspect(lines())), 0 })
    api.nvim_exec_autocmds("CursorMoved", { buffer = 0 })
end
local function expect(want, got)
    assert(vim.deep_equal(want, got), "expected " .. vim.inspect(want) .. ", got " .. vim.inspect(got))
end

vim.cmd.runtime "plugin/acp.lua"
acp.start { show = false, mcp_servers = {} }
assert(vim.wait(1000, function() return acp.info().status == "ready" end))
acp.render()
api.nvim_set_current_buf(acp.buffer())
keys "GiFirst question<CR><Esc>"
expect("First question", prompts[1].params.prompt[1].text)
chunk "First answer\nDelete this\nAnd this\nKeep this"
acp.render()
move "First answer"
expect(false, vim.bo.modifiable)
assert(not pcall(api.nvim_buf_set_lines, 0, row "First answer" - 1, row "First answer", false, { "Changed" }))
chunk " — still streaming\nNext line"
assert(vim.wait(1000, function() return row "Keep this — still streaming" ~= nil end), vim.inspect(lines()))
expect(1, #prompts)

rpc { id = prompts[1].id, result = { stopReason = "end_turn" } }
acp.attach_image_data("image/jpeg", "unused")
acp.render()
assert(row "[Image]")
move "[Image]"
keys "dd"
assert(not row "[Image]")

if
    vim.fn.executable "magick" == 1
    or vim.fn.executable "convert" == 1
    or vim.fn.executable "sips" == 1
    or vim.fn.executable "ffmpeg" == 1
then
    local wide_png =
        vim.base64.decode "iVBORw0KGgoAAAANSUhEUgAAAMgAAAAUCAIAAABHxuWdAAAAQklEQVR42u3SQQ0AAAjEsLOABSzg3xsi4NmkCpaleuBdJMBYGAtjgbEwFsYCY2EsjAXGwlgYC4yFsTAWGAtjYSy4W3HmOhu/pg4SAAAAAElFTkSuQmCC"
    local sent_png
    local orig_img = vim.ui.img
    vim.ui.img = {
        set = function(data_or_id)
            if type(data_or_id) == "string" then sent_png = data_or_id end
            return 1
        end,
        del = function() end,
        _supported = function() return true end,
    }
    acp.attach_image_data("image/png", wide_png)
    acp.render()
    assert(type(sent_png) == "string", "expected PNG thumbnail to be transmitted")
    local function u32(s, pos)
        local a, b, c, d = s:byte(pos, pos + 3)
        return ((a * 256 + b) * 256 + c) * 256 + d
    end
    local tw, th = u32(sent_png, 17), u32(sent_png, 21)
    assert(math.abs((tw / th) - 1.25) < 0.05, ("expected cover aspect ~1.25, got %dx%d"):format(tw, th))
    acp.clear_attachments()
    acp.render()
    vim.ui.img = orig_img
end

-- A line insertion in history or a redraw must not move the draft into history.
keys "GiFollow-up<C-j>second line<Esc>"
acp.attach_image_data("image/jpeg", "image bytes")
acp.render()
move "second line"
keys "<CR>"
expect({
    { type = "text", text = "Follow-up\nsecond line" },
    { type = "image", mimeType = "image/jpeg", data = vim.base64.encode "image bytes" },
}, prompts[2].params.prompt)
acp.render()
assert(user_row "Follow-up" and user_row "second line" and user_row "[Image]", vim.inspect(lines()))
assert(row "First answer" and row "Keep this — still streaming")
expect("", lines()[#lines()])

move "First answer"
local cursor = api.nvim_win_get_cursor(0)
chunk "Another reply"
assert(vim.wait(1000, function() return row "Another reply" ~= nil end))
assert(user_row "First question" and row "First answer")
expect(cursor, api.nvim_win_get_cursor(0))
expect("", lines()[#lines()])
local tick = api.nvim_buf_get_changedtick(0)
acp.render()
expect(tick, api.nvim_buf_get_changedtick(0))

update {
    sessionUpdate = "tool_call",
    toolCallId = "test-tool",
    title = "Print working directory",
    kind = "execute",
    status = "in_progress",
    rawInput = { command = "pwd" },
}
acp.render()
local tool = assert(row "<!-- [Shell] pwd [in_progress] -->", vim.inspect(lines()))
local count = #lines()
update {
    sessionUpdate = "tool_call_update",
    toolCallId = "test-tool",
    status = "completed",
    rawOutput = { stdout = "/example" },
}
acp.render()
expect("<!-- [Shell] pwd [completed] -->", lines()[tool])
expect(count, #lines())
update {
    sessionUpdate = "tool_call",
    toolCallId = "test-bash",
    name = "bash",
    title = "List files",
    rawInput = { command = "ls" },
}
acp.render()
assert(row "<!-- [Shell] ls [pending] -->", vim.inspect(lines()))
update { sessionUpdate = "tool_call_update", toolCallId = "test-bash", title = "Bash: list files" }
acp.render()
assert(row "<!-- [Shell] ls [pending] -->", vim.inspect(lines()))

update {
    sessionUpdate = "tool_call",
    toolCallId = "test-edit",
    title = "Edit settings",
    kind = "edit",
    status = "in_progress",
}
local edit_contents = {
    { type = "diff", path = "/repo/settings.txt", oldText = "keep\nold\n", newText = "keep\nnew\n" },
    { type = "diff", path = "/repo/created.txt", oldText = vim.NIL, newText = "created\n" },
    { type = "content", content = { type = "text", text = "Hidden tool output" } },
}
update {
    sessionUpdate = "tool_call_update",
    toolCallId = "test-edit",
    status = "completed",
    content = edit_contents,
}
acp.render()
assert(row "<!-- [Edit] /repo/settings.txt +2 -1 [completed] -->", vim.inspect(lines()))
assert(not row "```diff" and not row "Hidden tool output")
local with_diff = lines()
update { sessionUpdate = "tool_call_update", toolCallId = "test-edit", content = edit_contents }
acp.render()
expect(with_diff, lines())

local function divider()
    local ns = api.nvim_get_namespaces().acp_rule
    local rule = api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true })[1]
    return rule[4].virt_lines[2]
end
local function queued_count()
    local chunks = divider()
    return tonumber(chunks[1][1]:match "(%d+) queued%s*$") or 0
end

expect(0, queued_count())
keys "GiSteer first<C-j>full detail<CR><Esc>"
assert(vim.wait(1000, function() return queued_count() == 1 end))
assert(acp.ask "Steer second")
assert(vim.wait(1000, function() return queued_count() == 2 end))
expect(2, #prompts)
assert(not user_row "Steer first" and not user_row "Steer second")
assert(row "Steer first" and row "full detail" and row "Steer second")
local namespaces = api.nvim_get_namespaces()
local rule = api.nvim_buf_get_extmarks(0, namespaces.acp_rule, 0, -1, {})[1]
expect(row "Steer first" - 1, rule[2])
local queue_mark = api.nvim_buf_get_extmarks(0, namespaces.acp_queue, 0, -1, { details = true })[1]
expect("AcpHint", queue_mark[4].hl_group)

assert(acp.ask("Bring image", { { mime = "image/jpeg", data = vim.base64.encode "queued image" } }))
acp.render()
keys "Gu"
expect(2, queued_count())
expect({ "Bring image", "[Image]" }, vim.list_slice(lines(), #lines() - 1))
acp.clear_attachments()
acp.render()
move "Bring image"
keys "dd"
acp.render()
keys "Giunfinished draft<Esc>"
assert(acp.ask "Recall me\nsecond recalled line")
acp.render()
move "second recalled line"
keys "u"
expect({ "Recall me", "second recalled line", "", "unfinished draft" }, vim.list_slice(lines(), #lines() - 3))
expect(2, queued_count())

move "full detail"
keys "i"
expect("full detail", lines()[#lines()])
keys "GA temporary<Esc>"
chunk "Streamed while editing"
assert(vim.wait(1000, function() return row "Streamed while editing" ~= nil end))
keys "Gu"
expect("full detail", lines()[#lines()])
assert(row "Streamed while editing" and row "Steer second")
keys "GA revised<Esc>"
rpc { id = prompts[2].id, result = { stopReason = "end_turn" } }
acp.render()
expect(2, #prompts)
expect(2, queued_count())
keys "G<CR>"
assert(vim.wait(1000, function() return queued_count() == 1 end))
expect("Steer first\nfull detail revised", prompts[3].params.prompt[1].text)
assert(user_row "Steer first" and user_row "full detail revised" and not user_row "Steer second")
expect({ "Recall me", "second recalled line", "", "unfinished draft" }, vim.list_slice(lines(), #lines() - 3))
move "Recall me"
keys "dG"
acp.render()
rpc { id = prompts[3].id, result = { stopReason = "end_turn" } }
assert(vim.wait(1000, function() return queued_count() == 0 end))
expect("Steer second", prompts[4].params.prompt[1].text)
assert(acp.info().busy and user_row "Steer second")
local function activity()
    local first = divider()[1]
    return first[2] == "AcpActivity" and first[1] or ""
end
assert(activity():match "^%S+ thinking%s*$")
chunk "Steered reply"
assert(vim.wait(1000, function() return activity():match "^%S+ working%s*$" end))
local frame = activity()
local animation_tick = api.nvim_buf_get_changedtick(0)
assert(vim.wait(1000, function() return activity() ~= frame end))
expect(animation_tick, api.nvim_buf_get_changedtick(0))
rpc { id = prompts[4].id, result = { stopReason = "end_turn" } }
assert(vim.wait(1000, function() return activity() == "" end))

local requests = {}
local fork_boundary_valid = false
local function user_message(id, text) return { type = "user", id = id, text = text } end
vim.system = function(argv, opts, callback)
    expect(vim.fn.getcwd(), opts.cwd)
    requests[#requests + 1] = argv
    local data
    if argv[4] == "session.message.list" and vim.list_contains(argv, "order=asc") then
        data = {
            data = { user_message("msg_first", "First question"), user_message("msg_target", "Follow-up\nsecond line") },
            cursor = { next = "more" },
        }
    elseif argv[4] == "session.message.list" then
        assert(vim.list_contains(argv, "cursor=more"))
        data = {
            data = { user_message("msg_3", "Steer first\nfull detail revised"), user_message("msg_4", "Steer second") },
        }
    else
        expect("session.fork", argv[4])
        expect("sessionID=test", argv[6])
        expect({ before = "msg_target" }, vim.json.decode(argv[8]))
        data = {
            id = "branch",
            fork = {
                sessionID = "test",
                boundary = {
                    type = "before",
                    messageID = fork_boundary_valid and "msg_target" or "msg_first",
                },
            },
        }
    end
    callback { code = 0, stdout = vim.json.encode { data = data } }
    return {}
end
local warning
vim.notify = function(message) warning = message end

move(user_row "Follow-up")
keys "i"
assert(row("Follow-up", user_row "Follow-up" + 1))
move(row("second line", user_row "second line" + 1))
keys "A revised<CR><Esc>"
assert(vim.wait(1000, function() return warning ~= nil end))
assert(warning:match "fork boundary")
assert(user_row "Steer second" and row "second line revised")
expect("test", acp.info().session_id)
expect(4, #prompts)

fork_boundary_valid = true
move "second line revised"
keys "<CR>"
assert(vim.wait(1000, function() return #prompts == 5 end))
expect(6, #requests)
expect("branch", resumed)
expect("branch", prompts[5].params.sessionId)
expect("Follow-up\nsecond line revised", prompts[5].params.prompt[1].text)
expect(vim.base64.encode "image bytes", prompts[5].params.prompt[2].data)
assert(user_row "First question" and row "First answer" and user_row "second line revised")
assert(
    not user_row "second line" and not row "Another reply" and not user_row "Steer second" and not row "Steered reply"
)
rpc {
    method = "session/update",
    params = {
        sessionId = "test",
        update = {
            sessionUpdate = "agent_message_chunk",
            content = { type = "text", text = "Stale update" },
        },
    },
}
acp.render()
assert(not row "Stale update")

rpc { id = prompts[5].id, result = { stopReason = "end_turn" } }
vim.system = function(argv, _, callback)
    expect("sessionID=branch", argv[6])
    local data
    if argv[4] == "session.message.list" then
        data = {
            data = {
                user_message("msg_prefix", "First question"),
                user_message("msg_revised", "Follow-up\nsecond line revised"),
            },
        }
    else
        expect({ before = "msg_revised" }, vim.json.decode(argv[8]))
        data = {
            id = "branch2",
            fork = {
                sessionID = "branch",
                boundary = {
                    type = "before",
                    messageID = "msg_revised",
                },
            },
        }
    end
    callback { code = 0, stdout = vim.json.encode { data = data } }
    return {}
end
keys "Gu"
assert(vim.wait(1000, function() return acp.info().session_id == "branch2" end))
assert(user_row "First question" and not user_row "Follow-up")
expect(5, #prompts)

vim.cmd "enew"
resumed = nil
agent_capabilities = { loadSession = true, sessionCapabilities = { list = {} } }
acp.open { cmd = { "agent", "acp" }, show = false, mcp_servers = {} }
assert(vim.wait(1000, function() return acp.info().status == "ready" end))
acp.render()
api.nvim_set_current_buf(acp.buffer())
assert(api.nvim_buf_get_name(0):match "^acp://.+%-%d+$", api.nvim_buf_get_name(0))
assert(api.nvim_buf_get_name(0) ~= "acp://" .. acp.buffer(), api.nvim_buf_get_name(0))
expect("# Test harness · test", lines()[1])
keys "GiCursor prompt<CR><Esc>"
rpc { id = prompts[6].id, result = { stopReason = "end_turn" } }
acp.render()
warning = nil
keys "Gu"
expect(nil, warning)
move(user_row "Cursor prompt")
vim.cmd "AcpRewind"
expect("ACP: the connected agent does not support history rewrites", warning)
assert(user_row "Cursor prompt")
expect("test", acp.info().session_id)
assert(vim.v.errmsg == "", vim.v.errmsg)
