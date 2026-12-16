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
