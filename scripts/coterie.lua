---@param message any
local function fail(message)
    io.stderr:write(tostring(message), "\n")
    os.exit(1)
end

local HELP = [[
Run Lua against Coterie in an isolated Neovim process:
  nvim -l "$COTERIE_CLIENT" 'list_agents()'
  nvim -l "$COTERIE_CLIENT" <<'LUA'
  ...
  LUA

Each tool is a Lua function that returns a string (or raises an error):
  list_harnesses()
    Configured harnesses, install status, and known model/effort choices.
  list_agents()
    Live sessions, addresses, and status; your session is marked (you).
  launch_agent_ui { name, harness, prompt?, cwd?, model?, effort? }
    Start a hidden worker and return its acp:// buffer URI.
    Names match [A-Za-z0-9_.-]+. Pass a Git worktree path as cwd for isolated edits.
    Model and effort use fuzzy matching.
  set_agent_model { name, model }
    Request a model change on a live session (works during an active turn).
  send_agent { name, message }
    Send, steer into an active turn, or queue a message and return immediately.
  ask_agent { name, message, timeout_seconds? }
  ask_agent { name, request_id, timeout_seconds? }
    Send a message and wait for the reply (default 600s, max 3600s).
    A timeout or incoming peer message pauses the wait without stopping the worker;
    resume with request_id (omit message) instead of resending.
  wait_agent { names?, any?, timeout_seconds? }
    Wait for named workers (or all other named workers if names is omitted) to become
    idle (default 600s, max 3600s). Set any = true to return on the first idle worker.
    A timeout ends only the wait; workers keep running.
  read_agent { name, all? }
    Read the latest reply, or the full transcript when all = true.
    Works on live sessions and archived root threads (acp://... URIs with snapshots).
    Unsent drafts stay private.
  stop_agent { name }
    Stop a running worker and close its buffer.

Notes:
  - Address sessions by worker name, acp:// URI, session ID, or token.
  - Peer messages arrive prefixed with [from <address>] and print on stderr under
    "Incoming messages:" when delivered alongside a tool call.
  - Filter, search, or compare large transcripts in Lua before printing.
]]

if arg[1] == "--help" or arg[1] == "-h" then
    io.write(HELP)
    return
end

local address = vim.env.COTERIE_PIPE or fail "COTERIE_PIPE is not set"
local key = vim.env.COTERIE_KEY or fail "COTERIE_KEY is not set"

local function call(tool, args)
    local data = vim.json.encode { key = key, tool = tool, args = args or {} } .. "\n"
    if #data > 4 * 1024 * 1024 then error("Coterie request exceeds 4 MiB", 0) end
    local pipe = assert(vim.uv.new_pipe(false))
    local chunks, done, reason = {}, false, nil
    local function finish(err)
        done, reason = true, err
        if not pipe:is_closing() then pipe:close() end
    end
    local connected, connect_err = pipe:connect(address, function(err)
        if err then return finish(err) end
        pipe:read_start(function(read_err, chunk)
            if read_err or not chunk then return finish(read_err) end
            chunks[#chunks + 1] = chunk
        end)
        local queued, queue_err = pipe:write(data, function(write_err)
            if write_err then finish(write_err) end
        end)
        if not queued then finish(queue_err) end
    end)
    if not connected then finish(connect_err) end
    if not vim.wait(3620000, function() return done end, 10) then finish("Coterie request interrupted") end
    if reason then error(reason, 0) end
    if #chunks == 0 then error("Coterie connection closed without a response", 0) end
    local result = vim.json.decode(table.concat(chunks))
    if result.peer_messages and #result.peer_messages > 0 then
        io.stderr:write("Incoming messages:\n\n", table.concat(result.peer_messages, "\n\n"), "\n")
        io.stderr:flush()
    end
    if result.error then error(result.error, 0) end
    return result.value
end

local env = setmetatable({}, { __index = _G })

---@type Coterie.Tool[]
local tools = {
    "list_agents",
    "list_harnesses",
    "launch_agent_ui",
    "set_agent_model",
    "send_agent",
    "ask_agent",
    "wait_agent",
    "read_agent",
    "stop_agent",
}

for _, tool in ipairs(tools) do
    env[tool] = function(args) return call(tool, args) end
end

local source = arg[1] or io.read "*a"
local chunk, syntax_error = loadstring("return " .. source, "=input")
if not chunk then
    chunk, syntax_error = loadstring(source, "=input")
end
if not chunk then return fail(syntax_error) end

local ok, value = pcall(setfenv(chunk, env))
if not ok then fail(value) end
if value ~= nil then print(type(value) == "table" and vim.inspect(value) or value) end
