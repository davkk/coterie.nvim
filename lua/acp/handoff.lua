local history = require "acp.history"
local M = {}

local function directory() return history.path() .. ".handoffs" end

function M.path(token, seq) return vim.fs.joinpath(directory(), ("%s-%02d.md"):format(token or "session", seq or 1)) end

function M.prompt(opts)
    opts = type(opts) == "table" and opts or {}
    local intro = opts.same_harness
            and "Write a handoff document for a fresh coding agent session that will continue this work. The new session has not seen this conversation."
        or "Write a handoff document for another coding agent in a different harness that will continue this session. The new agent has not seen this conversation."
    local lines = {
        intro,
        "",
        "Use your context-compaction ability to produce a concise, self-contained Markdown handoff covering what matters to continue the work, such as:",
        "- Goal and task context, including explicit user requirements and preferences.",
        "- What is known, what remains uncertain, competing explanations, and what would change the current direction.",
        "- Current state: what has been tried, what is done or verified, and what is still in progress.",
        "- Key decisions and reasoning; important files, paths, commands, results, dead ends, pitfalls, and constraints.",
        "- Open threads and possible next steps.",
        "",
    }
    if type(opts.focus) == "string" and vim.trim(opts.focus) ~= "" then
        lines[#lines + 1] = "Focus especially on: " .. vim.trim(opts.focus)
        lines[#lines + 1] = ""
    end
    lines[#lines + 1] = "If this session already includes a handoff from an earlier harness, carry forward what is still relevant."
    lines[#lines + 1] = "Do not call tools or change files. Respond with only the Markdown handoff document, without a preamble or enclosing code fence."
    return table.concat(lines, "\n")
end

function M.strip_fence(text)
    text = tostring(text or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
    text = text:match "^%s*(.-)%s*$" or ""
    local lines = vim.split(text, "\n", { plain = true })
    if #lines >= 3 and lines[1]:match "^```" and lines[#lines]:match "^```%s*$" then
        text = table.concat(vim.list_slice(lines, 2, #lines - 1), "\n")
    end
    return vim.trim(text)
end

function M.write(token, seq, text)
    local dir = directory()
    ---@diagnostic disable-next-line: param-type-mismatch -- :help mkdir() takes numeric permission bits (0700).
    vim.fn.mkdir(dir, "p", 448)
    local path = M.path(token, seq)
    history.write_file(dir .. "/tmp-XXXXXX", text .. "\n", path)
    return path
end

function M.has_context(blocks, system_notification)
    for _, block in ipairs(blocks or {}) do
        if block.kind == "user" and not (system_notification and system_notification(block)) then return true end
        if block.kind == "agent" and (block.text or "") ~= "" then return true end
    end
    return false
end

local function read_file(path)
    if type(path) ~= "string" or path == "" then return nil end
    local file = io.open(path, "r")
    if not file then return nil end
    local content = file:read "*a"
    file:close()
    if type(content) ~= "string" then return nil end
    content = vim.trim(content)
    return content ~= "" and content or nil
end

function M.context_text(pending)
    local from = pending.from and pending.from ~= "" and (" from " .. pending.from) or ""
    local body = read_file(pending.path) or tostring(pending.text or "")
    local lines = {
        "Context handoff" .. from .. " (prior conversation context, not a new request):",
        "",
    }
    if type(pending.source_uri) == "string" and pending.source_uri ~= "" then
        lines[#lines + 1] = (
            "Prior thread: %s (only if you need exact details omitted here: read_agent { name = %q } for the last reply, or filter all = true in Lua)."
        ):format(pending.source_uri, pending.source_uri)
        lines[#lines + 1] = ""
    end
    lines[#lines + 1] = body
    lines[#lines + 1] = ""
    lines[#lines + 1] = "End of handoff. Continue with the user's message below."
    lines[#lines + 1] = ""
    lines[#lines + 1] = ""
    return table.concat(lines, "\n")
end

return M
