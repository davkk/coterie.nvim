local SUBCOMMANDS = {
    "new",
    "handoff",
    "resume",
    "inbox",
    "settle",
    "id",
    "agent",
    "agents",
    "harness",
    "model",
    "effort",
    "reasoning",
    "verbosity",
    "diff",
    "diffs",
    "cancel-edit",
    "reply",
    "rewind",
    "reload",
    "question",
    "help",
}

local function harness_names()
    local raw = vim.g.coterie
    local names = {}
    if type(raw) ~= "table" then return names end
    for name, cmd in pairs(raw) do
        if type(name) == "string" and (type(cmd) == "table" or type(cmd) == "string") then names[#names + 1] = name end
    end
    table.sort(names)
    return names
end

local function in_list(list, value)
    for _, item in ipairs(list) do
        if item == value then return true end
    end
    return false
end

local function loaded_acp()
    local ok, acp = pcall(require, "acp")
    return ok and type(acp) == "table" and acp or nil
end

local function complete(arglead, cmdline, _)
    local lead = arglead or ""
    local words = vim.split(vim.trim(cmdline), "%s+")
    local tokens = {}
    for i = 2, #words do
        tokens[#tokens + 1] = words[i]
    end
    local ends_space = cmdline:match "%s$" ~= nil
    if #tokens == 0 or (not ends_space and #tokens == 1) then
        local out = {}
        for _, name in ipairs(SUBCOMMANDS) do
            if vim.startswith(name, lead) then out[#out + 1] = name end
        end
        for _, name in ipairs(harness_names()) do
            if vim.startswith(name, lead) then out[#out + 1] = name end
        end
        return out
    end
    local sub = tokens[1]
    if sub ~= "harness" and in_list(harness_names(), sub) then
        if (#tokens == 1 and ends_space) or (#tokens == 2 and not ends_space) then
            local acp = loaded_acp()
            return acp and acp.complete_session(lead, { harness = sub }) or {}
        end
        return {}
    elseif sub == "agent" then
        local acp = loaded_acp()
        return acp and acp.complete_agent(lead) or {}
    elseif sub == "model" then
        local acp = loaded_acp()
        if not acp then return {} end
        if (#tokens == 2 and ends_space) or (#tokens == 3 and not ends_space) then
            return acp.complete_reasoning(lead)
        end
        return acp.complete_model(lead)
    elseif sub == "effort" or sub == "reasoning" then
        local acp = loaded_acp()
        return acp and acp.complete_reasoning(lead) or {}
    elseif sub == "resume" then
        local acp = loaded_acp()
        return acp and acp.complete_session(lead) or {}
    elseif sub == "new" or sub == "harness" or sub == "handoff" then
        if sub == "handoff" and ((#tokens >= 2 and ends_space) or #tokens > 2) then return {} end
        local out = {}
        for _, name in ipairs(harness_names()) do
            if vim.startswith(name, lead) then out[#out + 1] = name end
        end
        return out
    elseif sub == "verbosity" or sub == "diff" or sub == "diffs" then
        local choices = sub == "verbosity" and require("acp.config").verbosity_levels or { "on", "off" }
        local out = {}
        for _, value in ipairs(choices) do
            if vim.startswith(value, lead) then out[#out + 1] = value end
        end
        return out
    elseif sub == "question" then
        local out = {}
        for _, value in ipairs { "cancel", "decline" } do
            if vim.startswith(value, lead) then out[#out + 1] = value end
        end
        return out
    end
    return {}
end

local function show_help()
    vim.notify(
        table.concat({
            "Coterie commands:",
            ":Coterie                     new draft thread (harness picker)",
            ":Coterie <harness>           new draft thread with a named harness",
            ":Coterie <harness> <session> resume a session with that harness",
            ":Coterie new [harness|cmd]   new draft thread in the current window",
            ":Coterie handoff [harness] [note]  continue in a fresh inbox thread",
            ":Coterie resume [session]    resume a session",
            ":Coterie inbox               open the inbox",
            ":Coterie settle              settle and close the current session",
            ":Coterie id                  show the current session ID and resume command",
            ":Coterie agent <name|bufnr>  switch to an agent",
            ":Coterie agents              list agent buffers and their status",
            ":Coterie harness [name]      switch harness in this conversation",
            ":Coterie model [model] [effort]  pick or set model and effort",
            ":Coterie effort [level]      pick or set effort",
            ":Coterie verbosity [level]   show or set tool verbosity (low, medium, high)",
            ":Coterie diff [on|off]       toggle or set inline edit diffs",
            "                             both settings affect the current and new ACP buffers",
            ":Coterie cancel-edit         cancel inline edit or clear draft",
            ":'<,'>Coterie reply          quote selected text in a chat draft",
            ":Coterie rewind              rewind to the user message under cursor",
            ":Coterie question cancel     cancel the active agent question",
            ":Coterie question decline    decline the active agent question",
            ":Coterie reload              reload ACP view/machine modules",
        }, "\n"),
        vim.log.levels.INFO
    )
end

local function run(args)
    local acp = require "acp"
    local trimmed = vim.trim(args.args)
    if trimmed == "reply" then
        if args.range == 0 then return vim.notify("ACP: select text and run :Coterie reply", vim.log.levels.WARN) end
        return acp.reply(args.line1, args.line2)
    end
    if args.range > 0 then return vim.notify("ACP: only :Coterie reply accepts a range", vim.log.levels.WARN) end
    if trimmed == "" then
        require("acp.inbox").open()
        return
    end
    local sub, rest = trimmed:match "^(%S+)%s*(.*)$"
    rest = rest or ""
    local names = harness_names()
    if sub ~= "harness" and in_list(names, sub) then
        local session_id = rest:match "^(%S+)"
        if session_id then
            acp.resume(session_id, { harness = sub, focus = true })
        else
            acp.open { harness = sub, focus = true }
        end
        return
    end
    if sub == "new" then
        local opts = { focus = true }
        if rest ~= "" then
            local first = rest:match "^(%S+)"
            if in_list(names, first) then
                opts.harness = first
            else
                opts.cmd = vim.fn.split(rest)
            end
        end
        acp.new_thread(opts)
    elseif sub == "handoff" then
        local harness, focus
        if rest ~= "" then
            local first, tail = rest:match "^(%S+)%s*(.*)$"
            if in_list(names, first) then
                harness = first
                focus = vim.trim(tail or "")
            else
                focus = rest
            end
        end
        acp.handoff { harness = harness, focus = focus ~= "" and focus or nil }
    elseif sub == "resume" then
        acp.resume(rest ~= "" and rest or nil)
    elseif sub == "inbox" then
        require("acp.inbox").open()
    elseif sub == "settle" then
        acp.settle()
    elseif sub == "id" then
        acp.show_session_id()
    elseif sub == "agents" or (sub == "agent" and rest == "") then
        acp.list_agents()
    elseif sub == "agent" then
        acp.switch_agent(rest)
    elseif sub == "harness" then
        acp.switch_harness(rest ~= "" and rest or nil)
    elseif sub == "model" then
        acp.set_model(rest ~= "" and rest or nil)
    elseif sub == "effort" or sub == "reasoning" then
        acp.set_reasoning(rest ~= "" and rest or nil)
    elseif sub == "verbosity" then
        local level = acp.set_verbosity(rest ~= "" and rest:lower() or nil)
        if not level then return vim.notify("ACP: usage: :Coterie verbosity low|medium|high", vim.log.levels.WARN) end
        vim.notify("ACP: tool verbosity " .. level, vim.log.levels.INFO)
    elseif sub == "diff" or sub == "diffs" then
        local requested = rest:lower()
        if requested ~= "" and requested ~= "on" and requested ~= "off" then
            return vim.notify("ACP: usage: :Coterie diff [on|off]", vim.log.levels.WARN)
        end
        local force
        if requested ~= "" then force = requested == "on" end
        local enabled = acp.toggle_diffs(force)
        vim.notify("ACP: edit diffs " .. (enabled and "on" or "off"), vim.log.levels.INFO)
    elseif sub == "cancel-edit" then
        acp.cancel_edit()
    elseif sub == "rewind" then
        acp.rewind_at_cursor()
    elseif sub == "question" then
        local action = vim.trim(rest):lower()
        if action == "cancel" then
            acp.cancel_question()
        elseif action == "decline" then
            acp.decline_question()
        else
            vim.notify("ACP: usage: :Coterie question cancel|decline", vim.log.levels.WARN)
        end
    elseif sub == "reload" then
        acp.reload()
    elseif sub == "help" then
        show_help()
    else
        vim.notify("ACP: unknown subcommand: " .. tostring(sub), vim.log.levels.WARN)
    end
end

vim.api.nvim_create_user_command("Coterie", run, { nargs = "*", range = true, complete = complete })

vim.keymap.set("x", "<Plug>(acp-reply)", ":Coterie reply<CR>", { silent = true, desc = "Quote selection in chat" })

local function configure_treesitter_context()
    local ok, tsc = pcall(require, "treesitter-context")
    if not ok or type(tsc) ~= "table" or type(tsc.setup) ~= "function" then return end
    local prev = type(tsc.config) == "table" and tsc.config.on_attach or nil
    tsc.setup {
        on_attach = function(buf)
            if vim.b[buf].acp_session == true then return false end
            if vim.api.nvim_buf_get_name(buf):match "^acp://" then return false end
            if prev then return prev(buf) end
            return true
        end,
    }
end

configure_treesitter_context()

local restore_group = vim.api.nvim_create_augroup("acp_restore", { clear = true })

vim.api.nvim_create_autocmd("SessionWritePre", {
    group = restore_group,
    callback = function()
        local ok, restore = pcall(require, "acp.restore")
        if ok then
            pcall(restore.refresh_history)
            pcall(restore.prepare_session_write)
        end
        local qok, elic = pcall(require, "acp.elicitation")
        if qok then pcall(elic.dismiss_all, "session_write") end
    end,
})
vim.api.nvim_create_autocmd("VimLeavePre", {
    group = restore_group,
    callback = function()
        local qok, elic = pcall(require, "acp.elicitation")
        if qok then pcall(elic.dismiss_all, "vim_leave") end
        local ok, registry = pcall(require, "acp.registry")
        if ok then pcall(registry.shutdown_agents) end
    end,
})
vim.api.nvim_create_autocmd("SessionLoadPost", {
    group = restore_group,
    callback = function()
        local ok, restore = pcall(require, "acp.restore")
        if not ok then return end
        if vim.v.startreason == "restart" then
            vim.schedule(function() pcall(restore.restore) end)
        else
            vim.schedule(function() pcall(restore.restore_inbox) end)
        end
    end,
})

vim.api.nvim_create_autocmd("BufReadCmd", {
    group = vim.api.nvim_create_augroup("acp_inbox", { clear = true }),
    pattern = "coterie://inbox",
    callback = function(ev)
        if vim.g.SessionLoad then
            vim.bo[ev.buf].swapfile = false
            return
        end
        require("acp.inbox").read(ev.buf)
    end,
})
