---@param message any
---@return string
local function fail(message)
    io.stderr:write(tostring(message), "\n")
    os.exit(1)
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
    if not vim.wait(3620000, function() return done end, 10) then finish "Coterie request interrupted" end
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

local env = setmetatable({}, {
    __index = function(_, key) return _G[key] end,
})

local script_path = debug.getinfo(1, "S").source:sub(2)
local root = vim.fs.dirname(vim.fs.dirname(script_path))
local tools = dofile(root .. "/lua/acp/tools.lua")

local function read_guide()
    local path = vim.env.COTERIE_GUIDE or (root .. "/docs/guide.md")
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
