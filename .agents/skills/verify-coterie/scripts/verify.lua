local fn, uv = vim.fn, vim.uv
local scripts = fn.fnamemodify(arg[0], ":p:h")
local repo = vim.fs.abspath(vim.env.COTERIE_REPO or fn.fnamemodify(scripts, ":h:h:h:h"))
local mock = scripts .. "/mock_acp_agent.py"
local root = vim.fs.abspath(vim.env.COTERIE_VERIFY_ROOT or "/tmp/coterie-verify")

local function check(ok, message)
    if not ok then error(message, 0) end
    return ok
end

local function directory(name)
    check(name and name:match "^[%w_][%w_.-]*$", "Expected an instance name, e.g. chat-1")
    local path = root .. "/" .. name
    local stat = uv.fs_lstat(path)
    check(not stat or stat.type == "directory", "Invalid verification directory: " .. path)
    return path
end

local function output(text, path)
    local file = path and assert(io.open(path, "w")) or io.stdout
    file:write(text, "\n")
    if path then file:close() end
end

local function request(path, code, ...)
    local channel = fn.sockconnect("pipe", path, { rpc = true })
    check(channel > 0, "Cannot connect to " .. path)
    local ok, value = pcall(vim.rpcrequest, channel, "nvim_exec_lua", code, { ... })
    fn.chanclose(channel)
    check(ok, value)
    return value
end

local function terminal(run, action, ...)
    return request(run .. "/terminal.sock", "return terminal." .. action .. "(...)", ...)
end

local function rpc(run, expr)
    check(expr, "Expected a Lua expression")
    if not expr:match "^return%s" then expr = "return " .. expr end
    return request(run .. "/nvim.sock", expr)
end

local function cleanup(run)
    if not uv.fs_stat(run .. "/.verify-pty") then return end
    if uv.fs_stat(run .. "/terminal.sock") then
        terminal(run, "stop")
        check(
            vim.wait(5000, function() return not uv.fs_stat(run .. "/terminal.sock") end, 30),
            "Terminal did not exit: " .. run
        )
    end
    for _, name in ipairs { "cache", "data", "state", "nvim.sock", "agent.pid" } do
        fn.delete(run .. "/" .. name, "rf")
    end
    assert(uv.fs_rmdir(run .. "/.verify-pty"))
end

local function launch(run)
    check(
        not uv.fs_stat(run .. "/terminal.sock") and not uv.fs_stat(run .. "/nvim.sock"),
        "Instance already running or stale sockets in " .. run
    )
    fn.mkdir(run, "p", "0700")
    check(uv.fs_mkdir(run .. "/.verify-pty", 448), "Instance reserved, run cleanup first: " .. run)
    for _, name in ipairs { "cache", "data", "state", "scenarios", "evidence" } do
        fn.mkdir(run .. "/" .. name, "p", "0700")
    end
    fn.writefile({ repo }, run .. "/repo")
    local job = fn.jobstart({
        vim.v.progpath,
        "--headless",
        "-u",
        "NONE",
        "-i",
        "NONE",
        "-c",
        "luafile " .. fn.fnameescape(scripts .. "/terminal.lua"),
    }, {
        detach = true,
        cwd = repo,
        env = {
            NVIM = "",
            NVIM_LISTEN_ADDRESS = "",
            NVIM_LOG_FILE = run .. "/nvim.log",
            COTERIE_VERIFY_RUN = run,
            COTERIE_REPO = repo,
            COTERIE_MOCK = mock,
            XDG_STATE_HOME = run .. "/state",
            XDG_DATA_HOME = run .. "/data",
            XDG_CACHE_HOME = run .. "/cache",
            MOCK_ACP_LOG = run .. "/agent.log",
            MOCK_ACP_SCENARIO_DIR = run .. "/scenarios",
            MOCK_ACP_PIDFILE = run .. "/agent.pid",
        },
    })
    check(job > 0, "Could not start terminal")
    local ready = vim.wait(10000, function()
        if not uv.fs_stat(run .. "/terminal.sock") or not uv.fs_stat(run .. "/nvim.sock") then return false end
        local ok, result = pcall(rpc, run, 'vim.v.vim_did_enter == 1 and vim.fn.exists(":Coterie") == 2')
        return ok and result == true
    end, 50)
    if not ready then
        local ok, pane = pcall(terminal, run, "pane")
        if ok then io.stderr:write(pane, "\n") end
        fn.jobstop(job)
        fn.jobwait({ job }, 2000)
        cleanup(run)
        error("Launch failed in " .. run, 0)
    end
    output(run)
end

local keys = {
    Enter = "\r",
    CR = "\r",
    Escape = "\27",
    Esc = "\27",
    Tab = "\t",
    Space = " ",
    BSpace = "\127",
    BS = "\127",
    Up = "\27OA",
    Down = "\27OB",
    Right = "\27OC",
    Left = "\27OD",
    Home = "\27OH",
    End = "\27OF",
    Delete = "\27[3~",
    PageUp = "\27[5~",
    PageDown = "\27[6~",
    ["S-Tab"] = "\27[Z",
}
local function key(s)
    local name = s:match "^<(.+)>$" or s
    local ctrl = name:match "^C%-([%a@%[\\%]%^_])$"
    if ctrl then return string.char(ctrl:upper():byte() % 32) end
    return keys[name] or s
end

local function main()
    local cmd = arg[1]
    if cmd == "stop-all" then
        if not uv.fs_stat(root) then return end
        for name, kind in vim.fs.dir(root) do
            if kind == "directory" and name:match "^[%w_][%w_.-]*$" then cleanup(directory(name)) end
        end
        return
    end
    local run = directory(arg[2])
    if cmd == "launch" then
        launch(run)
    elseif cmd == "cleanup" then
        cleanup(run)
    elseif cmd == "doctor" then
        check(#terminal(run, "pane") > 0, "No terminal screen")
        check(rpc(run, '#vim.api.nvim_list_uis() > 0 and vim.fn.exists(":Coterie") == 2'), "TUI or plugin missing")
        check(rpc(run, 'pcall(require, "acp")'), "Cannot require acp")
        check(fn.executable(mock) == 1, "Mock is not executable")
        local err = rpc(run, "vim.v.errmsg")
        check(err == "", err)
        output "ok: terminal, TUI, RPC, :Coterie, acp, mock and v:errmsg"
    elseif cmd == "rpc" then
        local result = rpc(run, arg[3])
        output(type(result) == "table" and vim.inspect(result) or tostring(result))
    elseif cmd == "send" then
        check(arg[3], "Expected keys")
        terminal(run, "send", table.concat(vim.tbl_map(key, vim.list_slice(arg, 3))))
    elseif cmd == "type" then
        terminal(run, "send", arg[3] or "")
    elseif cmd == "pane" then
        output(terminal(run, "pane"), arg[3])
    elseif cmd == "buf" then
        output(rpc(run, "vim.json.encode(vim.api.nvim_buf_get_lines(0, 0, -1, false))"), arg[3])
    elseif cmd == "resize" then
        local width, height = tonumber(arg[3]), tonumber(arg[4])
        check(width and height and width >= 12 and height >= 3, "Expected width and height")
        terminal(run, "resize", width, height)
    elseif cmd == "wait" then
        check(arg[3], "Expected a Lua expression")
        local why
        local ready = vim.wait(1000 * (tonumber(arg[4]) or 10), function()
            local ok, value = pcall(rpc, run, arg[3])
            why = tostring(value)
            return ok and value == true
        end, 100)
        check(ready, ("Timed out waiting for %s (last: %s)"):format(arg[3], why))
    else
        error("Use launch, doctor, send, type, rpc, wait, pane, buf, resize, cleanup or stop-all", 0)
    end
end

local ok, err = pcall(main)
if not ok then
    io.stderr:write(tostring(err), "\n")
    os.exit(1)
end
