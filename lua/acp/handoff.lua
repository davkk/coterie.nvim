local history = require "acp.history"
local M = {}

local function directory() return history.path() .. ".handoffs" end

function M.path(token, seq)
    return vim.fs.joinpath(directory(), ("%s-%02d.md"):format(token or "session", seq or 1))
end

function M.prompt()
    return table.concat({
        "Write a handoff document for another coding agent in a different harness that will continue this session. The new agent has not seen this conversation.",
        "",
        "Produce a concise, self-contained Markdown summary, like a context compaction:",
        "- Goal and task context, including explicit user requirements and preferences.",
        "- Current state: what is done and verified, and what is still in progress.",
        "- Key decisions and the reasoning behind them.",
        "- Important files, paths, commands, and results.",
        "- Dead ends, pitfalls, and constraints discovered.",
        "- Exact next steps.",
        "",
        "If this session already includes a handoff from an earlier harness, carry forward what is still relevant.",
        "Do not call tools or change files. Respond with only the Markdown handoff document, without a preamble or enclosing code fence.",
    }, "\n")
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

function M.context_text(pending)
    local from = pending.from and pending.from ~= "" and (" from " .. pending.from) or ""
    return table.concat({
        "Context handoff" .. from .. " (prior conversation context, not a new request):",
        "",
        tostring(pending.text or ""),
        "",
        "End of handoff. Continue with the user's message below.",
        "",
        "",
    }, "\n")
end

return M
