local M = {}

local function executable(cmd) return cmd and cmd[1] and vim.fs.basename(cmd[1]) end

function M.supported(cmd, caps)
    if executable(cmd) ~= "opencode" or cmd[2] ~= "acp" then return false end
    local sessions = caps and caps.sessionCapabilities
    return type(sessions) == "table" and type(sessions.resume) == "table"
end

local function api(cmd, cwd, session, operation, args, opts, done)
    local argv = { cmd[1], "api", "--standalone", operation, "--param", "sessionID=" .. session }
    vim.list_extend(argv, args)
    local ok = pcall(
        vim.system,
        argv,
        { cwd = cwd, text = true, timeout = 15000 },
        vim.schedule_wrap(function(result)
            local stdout = result.stdout or ""
            local empty = stdout:match "^%s*$" ~= nil or stdout:match "^%s*null%s*$" ~= nil
            local decoded, response = pcall(vim.json.decode, stdout)
            if opts.allow_empty and result.code == 0 and empty then
                done(nil, nil)
                return
            end
            if result.code ~= 0 or not decoded or type(response) ~= "table" then
                done(opts.failure or "could not update agent history")
                return
            end
            done(nil, response)
        end)
    )
    if not ok then done(opts.failure or "could not update agent history") end
end

function M.rewrite(cmd, cwd, session, prompts, target, done)
    local index, boundary = 0, nil
    local cursors = {}
    local function list(cursor)
        local args = { "--param", "type=user" }
        vim.list_extend(args, cursor and { "--param", "cursor=" .. cursor } or { "--param", "order=asc" })
        api(cmd, cwd, session, "session.message.list", args, {}, function(err, page)
            if err then
                done(nil, err)
                return
            end
            local messages = page and page.data
            local cursor_meta = page and page.cursor
            if messages == vim.NIL then messages = {} end
            if type(messages) == "table" and not vim.islist(messages) then
                if type(messages.data) == "table" then
                    cursor_meta = messages.cursor or cursor_meta
                    messages = messages.data
                elseif type(messages.items) == "table" and vim.islist(messages.items) then
                    messages = messages.items
                elseif type(messages.messages) == "table" and vim.islist(messages.messages) then
                    messages = messages.messages
                else
                    local keys = 0
                    for _ in pairs(messages) do
                        keys = keys + 1
                    end
                    if keys == 0 then messages = {} end
                end
            end
            if type(messages) ~= "table" or not vim.islist(messages) then
                done(nil, "invalid agent history")
                return
            end
            for _, message in ipairs(messages) do
                index = index + 1
                if
                    type(message) ~= "table"
                    or message.type ~= "user"
                    or type(message.id) ~= "string"
                    or type(message.text) ~= "string"
                    or prompts[index] ~= message.text
                then
                    done(nil, "agent history no longer matches this transcript")
                    return
                end
                if index == target then boundary = message.id end
            end
            local next_cursor = type(cursor_meta) == "table" and cursor_meta.next
            if type(next_cursor) == "string" and next_cursor ~= "" then
                if cursors[next_cursor] then
                    done(nil, "agent history pagination did not advance")
                else
                    cursors[next_cursor] = true
                    list(next_cursor)
                end
                return
            end
            if not boundary or index ~= #prompts then
                done(nil, "agent history no longer matches this transcript")
                return
            end
            local payload = vim.json.encode { messageID = boundary, files = false }
            api(cmd, cwd, session, "session.revert.stage", { "--data", payload }, {
                failure = "could not rewrite the conversation",
            }, function(stage_err, stage_result)
                if stage_err then
                    done(nil, stage_err)
                    return
                end
                local data = type(stage_result) == "table" and type(stage_result.data) == "table" and stage_result.data
                    or nil
                if data and data.messageID and data.messageID ~= boundary then
                    done(nil, "the agent did not confirm the requested rewrite boundary")
                    return
                end
                api(cmd, cwd, session, "session.revert.commit", {}, {
                    allow_empty = true,
                    failure = "could not commit the rewritten history",
                }, function(commit_err)
                    if not commit_err then
                        done { id = session }
                        return
                    end
                    api(cmd, cwd, session, "session.revert.clear", {}, {
                        allow_empty = true,
                        failure = "clear",
                    }, function() done(nil, commit_err) end)
                end)
            end)
        end)
    end
    list()
end

return M
