local IMAGE_NAME = "nvim-agent-rpc"

local function usage()
    return table.concat({
        IMAGE_NAME .. " - control coterie.nvim agents over Neovim RPC",
        "",
        "Usage:",
        "  " .. IMAGE_NAME .. " [options] <command> [args]",
        "",
        "Commands:",
        "  harnesses                          List configured ACP harnesses",
        "  launch <name> --harness <h>        Spawn a named worker (--model, --effort, --cwd, --prompt, --prompt-file)",
        "  set-model <name> <model>           Request a model change in a running session",
        "  send <name> <message>              Send without waiting, steering an active turn when supported",
        "  ask <name> <message> [--timeout N] Send a message and wait for the reply",
        "  wait [name...] [--any] [--timeout N] Wait for agents to become idle",
        "  read <name> [--all]                Read the latest reply or full transcript",
        "  list                               List live agents",
        "  stop <name>                        Stop an agent and close its buffer",
        "",
        "Options:",
        "  --socket <addr>   Neovim socket (default: $COTERIE_RPC_SOCKET, then $NVIM)",
        "  --token <token>   Calling session token (default: $COTERIE_SESSION_TOKEN)",
        "  --json            Print the result as JSON",
        "  --stdin           Read message/prompt text from stdin",
        "  --message-file <f> Read message from a file ('-' for stdin)",
        "  --prompt-file <f>  Read initial prompt from a file ('-' for stdin)",
        "  -h, --help        Show this help",
        "",
        "When run inside a coterie ACP session, the environment already sets",
        "$COTERIE_RPC_CLI, $COTERIE_RPC_SOCKET, $COTERIE_SESSION_TOKEN, and",
        "$COTERIE_SESSION_ADDRESS, so no options are needed.",
    }, "\n")
end

local function parse_args(raw)
    local copy = {}
    for i = 1, #raw do
        if i == 1 and raw[i] == "--" then
            -- strip separator inserted by the launcher
        else
            copy[#copy + 1] = raw[i]
        end
    end
    local positionals = {}
    local flags = {}
    local end_options = false
    local i = 1
    local value_flags = {
        socket = true,
        token = true,
        session = true,
        harness = true,
        model = true,
        effort = true,
        cwd = true,
        prompt = true,
        ["prompt-file"] = true,
        ["message-file"] = true,
        timeout = true,
    }
    local bool_flags = {
        json = true,
        all = true,
        any = true,
        stdin = true,
        help = true,
    }
    while i <= #copy do
        local token = copy[i]
        if end_options then
            positionals[#positionals + 1] = token
        elseif token == "--" then
            end_options = true
        elseif token == "-h" or token == "--help" then
            flags.help = true
        elseif token:sub(1, 2) == "--" then
            local name, inline = token:match "^%-%-(.-)=(.*)$"
            if not name then
                name = token:sub(3)
                inline = nil
            end
            if bool_flags[name] then
                if inline ~= nil then error("option --" .. name .. " does not take a value") end
                flags[name] = true
            elseif value_flags[name] then
                local value = inline
                if value == nil then
                    i = i + 1
                    value = copy[i]
                    if value == nil then error("option --" .. name .. " requires a value") end
                end
                flags[name] = value
            else
                error("unknown option: " .. token)
            end
        elseif token:sub(1, 1) == "-" and token ~= "-" then
            error("unknown option: " .. token)
        else
            positionals[#positionals + 1] = token
        end
        i = i + 1
    end
    return { positionals = positionals, flags = flags }
end

local function read_stream(path)
    if path == nil or path == "-" then return io.read "*a" or "" end
    local fh, err = io.open(path, "rb")
    if not fh then return nil, err end
    local data = fh:read "*a" or ""
    fh:close()
    return data
end

local function connect(socket)
    local ok, chan = pcall(vim.fn.sockconnect, "pipe", socket, { rpc = true })
    if not ok or type(chan) ~= "number" or chan <= 0 then
        local reason = ok and "sockconnect failed" or tostring(chan)
        return nil, "could not connect to Neovim socket " .. tostring(socket) .. ": " .. tostring(reason)
    end
    return chan
end

local function request(chan, method, rpc_args)
    local code = [[return require("acp_rpc").]] .. method .. [[(...)]]
    local ok, result = pcall(vim.rpcrequest, chan, "nvim_exec_lua", code, rpc_args)
    if not ok then return nil, tostring(result) end
    return result
end

local function wait_for_tool(chan, tool, tool_args, token, timeout_seconds)
    local result, err = request(chan, "call_tool", { tool, tool_args, token or "" })
    if not result then return nil, err end
    if result.status == "done" then return result end
    if result.status ~= "pending" then return nil, result.text or "unexpected RPC response" end
    local id = result.id
    local deadline = vim.uv.now() + ((tonumber(timeout_seconds) or 600) + 30) * 1000
    while true do
        if vim.uv.now() > deadline then return nil, "timed out waiting for RPC response" end
        vim.wait(100)
        local polled, poll_err = request(chan, "poll", { id })
        if not polled then return nil, poll_err end
        if polled.status == "done" or polled.status == "error" then return polled end
        if polled.status ~= "pending" then return nil, polled.text or "unexpected RPC response" end
    end
end

local function require_name(positionals, index, what)
    local value = positionals[index]
    if type(value) ~= "string" or value == "" then error("missing " .. what) end
    return value
end

local function positional_message(positionals, flags, start_index)
    local file = flags["message-file"]
    if file then return read_stream(file) end
    if flags.stdin or positionals[start_index] == "-" then return read_stream "-" end
    if #positionals < start_index then error "missing message" end
    local parts = {}
    for i = start_index, #positionals do
        parts[#parts + 1] = positionals[i]
    end
    local text = table.concat(parts, " ")
    if text == "" then error "message must be a non-empty string" end
    return text
end

local function command_request(parsed)
    local positionals = parsed.positionals
    local flags = parsed.flags
    local command = positionals[1]
    if command == "harnesses" or command == "list-harnesses" or command == "list_harnesses" then
        return "list_harnesses", {}, nil
    elseif command == "list" or command == "list-agents" or command == "list_agents" then
        return "list_agents", {}, nil
    elseif command == "launch" or command == "launch-agent-ui" or command == "launch_agent_ui" then
        local name = require_name(positionals, 2, "agent name")
        local harness = flags.harness
        if not harness or harness == "" then error "missing --harness" end
        local prompt = flags.prompt
        if flags["prompt-file"] then
            local data, err = read_stream(flags["prompt-file"])
            if not data then error("could not read prompt file: " .. tostring(err)) end
            prompt = data
        elseif flags.stdin then
            prompt = read_stream "-"
        end
        local args = { name = name, harness = harness }
        if flags.model and flags.model ~= "" then args.model = flags.model end
        if flags.effort and flags.effort ~= "" then args.effort = flags.effort end
        if flags.cwd and flags.cwd ~= "" then args.cwd = flags.cwd end
        if prompt and prompt ~= "" then args.prompt = prompt end
        return "launch_agent_ui", args, nil
    elseif command == "set-model" or command == "set-agent-model" or command == "set_agent_model" then
        local name = require_name(positionals, 2, "agent name")
        local model = require_name(positionals, 3, "model")
        if #positionals > 3 then error "quote model names that contain spaces" end
        return "set_agent_model", { name = name, model = model }, nil
    elseif command == "send" or command == "send-agent" or command == "send_agent" then
        local name = require_name(positionals, 2, "agent name")
        local message = positional_message(positionals, flags, 3)
        return "send_agent", { name = name, message = message }, nil
    elseif command == "ask" or command == "ask-agent" or command == "ask_agent" then
        local name = require_name(positionals, 2, "agent name")
        local message = positional_message(positionals, flags, 3)
        local args = { name = name, message = message }
        local timeout
        if flags.timeout ~= nil then
            timeout = tonumber(flags.timeout)
            if not timeout or timeout <= 0 then error "--timeout must be a positive number" end
            args.timeout_seconds = timeout
        end
        return "ask_agent", args, timeout
    elseif command == "wait" or command == "wait-agent" or command == "wait_agent" then
        local names = {}
        for i = 2, #positionals do
            names[#names + 1] = positionals[i]
        end
        local args = {}
        if #names > 0 then args.names = names end
        if flags.any then args.any = true end
        local timeout
        if flags.timeout ~= nil then
            timeout = tonumber(flags.timeout)
            if not timeout or timeout <= 0 then error "--timeout must be a positive number" end
            args.timeout_seconds = timeout
        end
        return "wait_agent", args, timeout
    elseif command == "read" or command == "read-agent" or command == "read_agent" then
        local name = require_name(positionals, 2, "agent name")
        local args = { name = name }
        if flags.all then args.all = true end
        return "read_agent", args, nil
    elseif command == "stop" or command == "stop-agent" or command == "stop_agent" then
        local name = require_name(positionals, 2, "agent name")
        return "stop_agent", { name = name }, nil
    end
    error("unknown command: " .. tostring(command))
end

local function write_out(text)
    text = tostring(text or "")
    io.stdout:write(text)
    if text == "" or text:sub(-1) ~= "\n" then io.stdout:write "\n" end
    io.stdout:flush()
end

local function main()
    local ok_parse, parsed = pcall(parse_args, arg)
    if not ok_parse then
        io.stderr:write(IMAGE_NAME .. ": " .. tostring(parsed) .. "\n")
        return 2
    end
    if parsed.flags.help or not parsed.positionals[1] or parsed.positionals[1] == "help" then
        write_out(usage())
        return 0
    end
    local ok_cmd, tool, tool_args, timeout = pcall(command_request, parsed)
    if not ok_cmd then
        io.stderr:write(IMAGE_NAME .. ": " .. tostring(tool) .. "\n")
        return 2
    end
    local flags = parsed.flags
    local socket = flags.socket or os.getenv "COTERIE_RPC_SOCKET" or os.getenv "NVIM"
    if not socket or socket == "" then
        io.stderr:write(IMAGE_NAME .. ": missing Neovim socket; set COTERIE_RPC_SOCKET or pass --socket\n")
        return 2
    end
    local token = flags.token or flags.session or os.getenv "COTERIE_SESSION_TOKEN"
    local chan, connect_err = connect(socket)
    if not chan then
        io.stderr:write(IMAGE_NAME .. ": " .. tostring(connect_err) .. "\n")
        return 2
    end
    local result, err = wait_for_tool(chan, tool, tool_args, token, timeout)
    pcall(vim.fn.chanclose, chan)
    if not result then
        io.stderr:write(IMAGE_NAME .. ": " .. tostring(err) .. "\n")
        return 2
    end
    if result.status == "error" then result = { isError = true, text = result.text or "request error" } end
    if flags.json then
        write_out(vim.json.encode { isError = result.isError == true, text = tostring(result.text or "") })
    else
        write_out(result.text or "")
    end
    return result.isError and 1 or 0
end

os.exit(main())
