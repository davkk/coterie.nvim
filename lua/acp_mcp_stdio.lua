local url = os.getenv "COTERIE_MCP_URL"

local function http_post(target, body)
    local host, port, path = target:match "^http://([^/:]+):(%d+)(/.*)$"
    if not host or not port or not path then return nil, "invalid MCP URL: " .. tostring(target) end
    local uv = vim.uv or vim.loop
    local tcp = uv.new_tcp()
    if not tcp then return nil, "could not allocate tcp handle" end
    local chunks, done, err = {}, false, nil
    local function finish(close)
        if close and tcp and not tcp:is_closing() then pcall(tcp.close, tcp) end
        done = true
    end
    tcp:connect(host, tonumber(port), function(connect_err)
        if connect_err then
            err = tostring(connect_err)
            finish(true)
            return
        end
        local request = table.concat({
            "POST " .. path .. " HTTP/1.1",
            "Host: " .. host .. ":" .. port,
            "Connection: close",
            "Content-Type: application/json",
            "Content-Length: " .. tostring(#body),
            "",
            body,
        }, "\r\n")
        tcp:write(request)
        tcp:read_start(function(read_err, chunk)
            if read_err then
                err = tostring(read_err)
                finish(true)
                return
            end
            if chunk then
                chunks[#chunks + 1] = chunk
            else
                finish(true)
            end
        end)
    end)
    if not vim.wait(3700000, function() return done end, 10) then
        finish(true)
        return nil, "HTTP request timed out"
    end
    if err then return nil, err end
    local raw = table.concat(chunks)
    local status = tonumber(raw:match "^HTTP/%d+%.%d+ (%d+)")
    local header_end = raw:find("\r\n\r\n", 1, true)
    local response_body = header_end and raw:sub(header_end + 4) or ""
    if status == 200 then return response_body end
    if status == 202 or status == 204 then return nil end
    return nil, "HTTP " .. tostring(status) .. ": " .. response_body
end

if type(url) == "string" and url ~= "" then
    for line in io.lines() do
        if line ~= "" then
            local body, err = http_post(url, line)
            if err then
                io.stderr:write("acp_mcp_stdio: " .. tostring(err) .. "\n")
            elseif body and body ~= "" then
                io.stdout:write(body .. "\n")
                io.stdout:flush()
            end
        end
    end
    os.exit(0)
end

local server = os.getenv "NVIM"
if not server or server == "" then
    io.stderr:write "acp_mcp_stdio: NVIM is not set\n"
    os.exit(1)
end
local ok, chan = pcall(vim.fn.sockconnect, "pipe", server, { rpc = true })
if not ok or chan == 0 then
    io.stderr:write "acp_mcp_stdio: could not connect to Neovim\n"
    os.exit(1)
end
local token = os.getenv "COTERIE_SESSION_TOKEN"
local code = [[return require("acp_mcp").handle_rpc_line(...)]]
for line in io.lines() do
    if line ~= "" then
        local requested, response = pcall(vim.rpcrequest, chan, "nvim_exec_lua", code, { line, token })
        if not requested then
            io.stderr:write("acp_mcp_stdio: " .. tostring(response) .. "\n")
        elseif response ~= nil and response ~= vim.NIL then
            io.stdout:write(response .. "\n")
            io.stdout:flush()
        end
    end
end
