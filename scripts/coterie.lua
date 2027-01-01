---@param message any
---@return string
local function fail(message)
    io.stderr:write(tostring(message), "\n")
    os.exit(1)
end

local address = vim.env.COTERIE_PIPE or fail "COTERIE_PIPE is not set"
local key = vim.env.COTERIE_KEY or fail "COTERIE_KEY is not set"

local REQUEST_TIMEOUT_MS = 3620000
local MAX_REQUEST = 4 * 1024 * 1024

local function start_call(tool, args, on_done)
    local data = vim.json.encode { key = key, tool = tool, args = args or {} } .. "\n"
    if #data > MAX_REQUEST then error("Coterie request exceeds 4 MiB", 0) end

    local pipe = assert(vim.uv.new_pipe(false))
    local timer = assert(vim.uv.new_timer())
    local chunks = {}
    local state = "pending"

    local function close_resources()
        if not timer:is_closing() then timer:close() end
        if not pipe:is_closing() then pipe:close() end
    end

    local function deliver(err)
        if err then return on_done(err) end
        if #chunks == 0 then return on_done "Coterie connection closed without a response" end
        local ok, result = pcall(vim.json.decode, table.concat(chunks))
        if not ok or type(result) ~= "table" then return on_done("Invalid Coterie response: " .. tostring(result)) end
        if result.peer_messages and #result.peer_messages > 0 then
            io.stderr:write("Incoming messages:\n\n", table.concat(result.peer_messages, "\n\n"), "\n")
            io.stderr:flush()
        end
        if result.error then return on_done(result.error) end
        on_done(nil, result.value)
    end

    local function settle(err)
        if state ~= "pending" then return end
        state = "settled"
        close_resources()
        vim.schedule(function()
            if state ~= "settled" then return end
            state = "done"
            deliver(err)
        end)
    end

    local function is_closing() return state == "cancelled" or state == "done" end

    local function close(callback)
        if state == "pending" or state == "settled" then
            state = "cancelled"
            close_resources()
        end
        if callback then callback() end
    end

    timer:start(REQUEST_TIMEOUT_MS, 0, function() settle "Coterie request interrupted" end)
    local connected, connect_err = pipe:connect(address, function(err)
        if err then return settle(err) end
        pipe:read_start(function(read_err, chunk)
            if read_err then return settle(read_err) end
            if not chunk then return settle() end
            chunks[#chunks + 1] = chunk
        end)
        local queued, queue_err = pipe:write(data, function(write_err)
            if write_err then settle(write_err) end
        end)
        if not queued then settle(queue_err) end
    end)
    if not connected then settle(connect_err) end
    return {
        close = function(first, second) close(type(first) == "function" and first or second) end,
        is_closing = is_closing,
    }
end

local function in_async_task()
    if type(vim.async) ~= "table" or type(vim.async.checkpoint) ~= "function" then return false end
    local co, is_main = coroutine.running()
    if co == nil or is_main then return false end
    return (pcall(vim.async.checkpoint))
end

local function call(tool, args)
    if in_async_task() then
        local err, value = vim.async.await(function(cb) return start_call(tool, args, cb) end)
        if err then error(err, 0) end
        return value
    end
    local done, err, value = false, nil, nil
    local handle = start_call(tool, args, function(call_err, call_value)
        done, err, value = true, call_err, call_value
    end)
    if not vim.wait(REQUEST_TIMEOUT_MS + 1000, function() return done end, 10) then
        handle.close()
        error("Coterie request interrupted", 0)
    end
    if err then error(err, 0) end
    return value
end

local env = setmetatable({}, {
    __index = function(_, name) return _G[name] end,
})

local script_path = debug.getinfo(1, "S").source:sub(2)
local root = vim.fs.dirname(vim.fs.dirname(script_path))
local tools = dofile(root .. "/lua/acp/tools.lua")

local function read_guide()
    local path = vim.env.COTERIE_GUIDE or (root .. "/skills/coterie/SKILL.md")
    local file, read_err = io.open(path, "r")
    if not file then error("Cannot read Coterie guide at " .. path .. ": " .. tostring(read_err)) end
    local text = file:read "*a"
    file:close()
    return text
end

for _, spec in ipairs(tools.specs) do
    local tool = {
        description = spec.description,
        args = spec.args,
    }
    setmetatable(tool, {
        __call = function(_, args)
            if spec.local_only then return read_guide() end
            return call(spec.name, args)
        end,
    })
    env[spec.name] = tool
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
