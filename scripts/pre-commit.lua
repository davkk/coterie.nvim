local unpack = table.unpack or unpack

local root
local tmp
local logdir
local json_path

local function cleanup()
    for _, path in ipairs { tmp, logdir, json_path } do
        if path then vim.fn.delete(path, "rf") end
    end
end

local function run(cmd, opts)
    opts = opts or {}
    opts.cwd = opts.cwd or root
    opts.text = true
    return vim.system(cmd, opts):wait()
end

local function output_of(result)
    local text = (result.stdout or "") .. (result.stderr or "")
    if text ~= "" and text:sub(-1) ~= "\n" then text = text .. "\n" end
    return text
end

local function read_file(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local data = file:read "*a"
    file:close()
    return data
end

local function write_file(path, data)
    local file = assert(io.open(path, "wb"))
    file:write(data)
    file:close()
end

local function require_tool(name)
    if vim.fn.executable(name) ~= 1 then error("required tool not found: " .. name, 0) end
end

local function staged_lua_files()
    local result = run {
        "git",
        "diff",
        "--cached",
        "--name-only",
        "-z",
        "--diff-filter=ACMR",
        "--",
        "*.lua",
    }
    if result.code ~= 0 then error("git diff failed: " .. output_of(result), 0) end
    local files = {}
    for _, path in ipairs(vim.split(result.stdout, "\0", { plain = true })) do
        if path ~= "" then files[#files + 1] = path end
    end
    table.sort(files)
    return files
end

local function index_entries(files)
    local result = run { "git", "ls-files", "-s", "-z", "--", unpack(files) }
    if result.code ~= 0 then error("git ls-files failed: " .. output_of(result), 0) end
    local entries = {}
    for _, entry in ipairs(vim.split(result.stdout, "\0", { plain = true })) do
        if entry ~= "" then
            local mode, sha, path = entry:match "^(%d+) (%x+) %d+\t(.*)$"
            if not mode then error("unexpected git ls-files entry: " .. entry, 0) end
            entries[path] = { mode = mode, sha = sha }
        end
    end
    return entries
end

local function apply_formatting(files, original, entries)
    local changes = {}
    for _, path in ipairs(files) do
        local formatted = read_file(tmp .. "/" .. path)
        if formatted ~= original[path] then changes[#changes + 1] = { path = path, content = formatted } end
    end
    if #changes == 0 then return end

    local updates = {}
    for _, change in ipairs(changes) do
        local entry = assert(entries[change.path], "missing index entry for " .. change.path)
        change.mode = entry.mode
        change.old_sha = entry.sha
        local hashed = run { "git", "hash-object", "-w", "--no-filters", "--", tmp .. "/" .. change.path }
        if hashed.code ~= 0 then error("git hash-object failed: " .. output_of(hashed), 0) end
        change.sha = vim.trim(hashed.stdout)
        updates[#updates + 1] = ("%s %s\t%s\0"):format(change.mode, change.sha, change.path)
    end
    local update = run({ "git", "update-index", "-z", "--index-info" }, { stdin = table.concat(updates) })
    if update.code ~= 0 then error("git update-index failed: " .. output_of(update), 0) end

    local unstaged = {}
    for _, change in ipairs(changes) do
        local worktree_path = root .. "/" .. change.path
        local worktree_content = read_file(worktree_path)
        local same_as_index = false
        if worktree_content ~= nil then
            local hashed = run { "git", "hash-object", "--no-filters", "--", worktree_path }
            same_as_index = hashed.code == 0 and vim.trim(hashed.stdout) == change.old_sha
        end
        if same_as_index then
            write_file(worktree_path, change.content)
        else
            unstaged[#unstaged + 1] = change.path
        end
        io.write("pre-commit: formatted " .. change.path .. "\n")
    end
    if #unstaged > 0 then
        io.stderr:write(
            "pre-commit: formatted staged copy only; left unstaged working tree changes untouched in "
                .. table.concat(unstaged, ", ")
                .. "\n"
        )
    end
end

local function luals_diagnostics()
    local result = run {
        "lua-language-server",
        "--check=" .. tmp,
        "--checklevel=Warning",
        "--check_format=json",
        "--check_out_path=" .. json_path,
        "--logpath=" .. logdir,
    }
    local raw = read_file(json_path)
    if not raw or raw == "" then
        io.stderr:write("pre-commit: LuaLS failed\n" .. output_of(result))
        return 1
    end
    local ok, report = pcall(vim.json.decode, raw)
    if not ok then
        io.stderr:write "pre-commit: could not parse LuaLS output\n"
        return 1
    end

    local prefix = vim.uri.from_fname(tmp)
    if prefix:sub(-1) ~= "/" then prefix = prefix .. "/" end
    local function relative_path(uri)
        if uri:sub(1, #prefix) ~= prefix then return nil end
        return vim.uri.decode(uri:sub(#prefix + 1))
    end

    local problems = {}
    for uri, diagnostics in pairs(report) do
        local path = relative_path(uri) or uri
        for _, diagnostic in ipairs(diagnostics) do
            local message = diagnostic.message:gsub("\n", " ")
            problems[#problems + 1] = {
                path = path,
                line = diagnostic.range.start.line + 1,
                column = diagnostic.range.start.character + 1,
                level = diagnostic.severity == 1 and "Error" or "Warning",
                code = diagnostic.code or "lua",
                message = message,
            }
        end
    end
    table.sort(problems, function(a, b)
        if a.path ~= b.path then return a.path < b.path end
        if a.line ~= b.line then return a.line < b.line end
        if a.column ~= b.column then return a.column < b.column end
        return a.message < b.message
    end)
    if #problems > 0 then
        io.stderr:write("pre-commit: LuaLS found " .. #problems .. " problem(s):\n")
        for _, problem in ipairs(problems) do
            io.stderr:write(
                ("%s:%d:%d: [%s] %s (%s)\n"):format(
                    problem.path,
                    problem.line,
                    problem.column,
                    problem.level,
                    problem.message,
                    problem.code
                )
            )
        end
        return 1
    end
    return 0
end

local function main()
    for _, tool in ipairs { "git", "lua", "stylua", vim.env.LUACHECK or "luacheck", "lua-language-server" } do
        require_tool(tool)
    end
    local probe = vim.system({ "git", "rev-parse", "--show-toplevel" }, { text = true }):wait()
    if probe.code ~= 0 then error("not inside a git repository", 0) end
    root = vim.trim(probe.stdout)

    local files = staged_lua_files()
    if #files == 0 then return 0 end

    tmp = vim.fn.tempname()
    logdir = vim.fn.tempname() .. "-luals-log"
    json_path = vim.fn.tempname() .. "-luals.json"
    vim.fn.mkdir(tmp, "p")
    vim.fn.mkdir(logdir, "p")

    local export = run { "git", "checkout-index", "--all", "--force", "--prefix=" .. tmp .. "/" }
    if export.code ~= 0 then error("git checkout-index failed: " .. output_of(export), 0) end

    local entries = index_entries(files)
    local original = {}
    for _, path in ipairs(files) do
        assert(entries[path], "missing index entry for " .. path)
        local content = read_file(tmp .. "/" .. path)
        if content == nil then error("staged file missing from index export: " .. path, 0) end
        original[path] = content
    end

    local formatted = run(vim.list_extend({ "stylua" }, files), { cwd = tmp })
    if formatted.code ~= 0 then error("StyLua failed\n" .. output_of(formatted), 0) end
    apply_formatting(files, original, entries)

    local lint = run({ "lua", "scripts/lint.lua" }, { cwd = tmp })
    if lint.code ~= 0 then
        io.stderr:write("pre-commit: lint failed\n" .. output_of(lint))
        return 1
    end
    return luals_diagnostics()
end

local ok, result = pcall(main)
local code = 0
if not ok then
    io.stderr:write("pre-commit: " .. tostring(result) .. "\n")
    code = 1
elseif result and result ~= 0 then
    code = result
end
cleanup()
os.exit(code)
