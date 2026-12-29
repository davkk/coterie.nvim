---@param message any
local function fail(message)
    io.stderr:write(tostring(message), "\n")
    os.exit(1)
end

local address = vim.env.NVIM or fail "NVIM is not set"
local token = vim.env.COTERIE_SESSION_TOKEN or fail "COTERIE_SESSION_TOKEN is not set"
local connected, channel = pcall(vim.fn.sockconnect, "pipe", address, { rpc = true })
if not connected then fail(channel) end

---@param method "call_tool"|"poll"
---@param ... any
---@return Coterie.Completed|Coterie.Pending|Coterie.PollError
local function rpc(method, ...)
    local code = ('return require("acp_rpc").%s(...)'):format(method)
    return vim.rpcrequest(channel, "nvim_exec_lua", code, { ... })
end

---@param tool Coterie.Tool
---@param args? Coterie.ToolArgs
---@return string
local function call(tool, args)
    local result = rpc("call_tool", tool, args or {}, token)
    local id = result.id
    while result.status == "pending" do
        vim.wait(200)
        result = rpc("poll", id)
    end
    if result.peer_messages and #result.peer_messages > 0 then
        io.stderr:write("Incoming messages:\n\n", table.concat(result.peer_messages, "\n\n"), "\n")
        io.stderr:flush()
    end
    if result.isError then error(result.text, 0) end
    return result.text
end

---@type table<Coterie.Tool, fun(args?: Coterie.ToolArgs): string>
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
if value ~= nil then print(value) end
