local M = {}

---@class Coterie.ToolArg
---@field name string
---@field type string
---@field required boolean
---@field description string

---@class Coterie.ToolSpec
---@field name string
---@field description string
---@field args Coterie.ToolArg[]
---@field local_only? boolean

---@type Coterie.ToolSpec[]
M.specs = {
    {
        name = "guide",
        description = "Return the full Coterie guide.",
        args = {},
        local_only = true,
    },
    {
        name = "list_agents",
        description = "List live sessions, addresses, and status; your session is marked (you).",
        args = {},
    },
    {
        name = "list_harnesses",
        description = "List configured harnesses, install status, and known model/effort choices.",
        args = {},
    },
    {
        name = "launch_agent",
        description = "Start a hidden worker and return its acp:// buffer URI. Model and effort use fuzzy matching.",
        args = {
            {
                name = "name",
                type = "string",
                required = true,
                description = "Worker name matching [A-Za-z0-9_.-]+.",
            },
            { name = "harness", type = "string", required = true, description = "Configured harness name." },
            { name = "prompt", type = "string", required = false, description = "Initial prompt for the worker." },
            {
                name = "cwd",
                type = "string",
                required = false,
                description = "Working directory, such as an existing Git worktree path.",
            },
            { name = "model", type = "string", required = false, description = "Model name; fuzzy matched." },
            { name = "effort", type = "string", required = false, description = "Effort level; fuzzy matched." },
        },
    },
    {
        name = "set_agent_model",
        description = "Request a model change on a live session (works during an active turn).",
        args = {
            {
                name = "name",
                type = "string",
                required = true,
                description = "Session name, address, session ID, or token.",
            },
            { name = "model", type = "string", required = true, description = "Model name." },
        },
    },
    {
        name = "send_agent",
        description = "Send, steer into an active turn, or queue a message and return immediately.",
        args = {
            {
                name = "name",
                type = "string",
                required = true,
                description = "Session name, address, session ID, or token.",
            },
            { name = "message", type = "string", required = true, description = "Message text." },
        },
    },
    {
        name = "ask_agent",
        description = "Send a message and wait for the reply. A timeout or incoming peer message pauses the wait without stopping the worker; resume with request_id (omit message) instead of resending. Default 600s, max 3600s.",
        args = {
            {
                name = "name",
                type = "string",
                required = true,
                description = "Session name, address, session ID, or token.",
            },
            {
                name = "message",
                type = "string",
                required = false,
                description = "Message text; omit when resuming with request_id.",
            },
            {
                name = "request_id",
                type = "string",
                required = false,
                description = "Pending request ID to resume.",
            },
            {
                name = "timeout_seconds",
                type = "number",
                required = false,
                description = "Wait timeout in seconds (default 600, max 3600).",
            },
        },
    },
    {
        name = "wait_agent",
        description = "Wait for named workers (or all other named workers when names is omitted) to become idle. A timeout ends only the wait; workers keep running. Default 600s, max 3600s.",
        args = {
            {
                name = "names",
                type = "string[]",
                required = false,
                description = "Worker names to wait for; omit for all other named workers.",
            },
            {
                name = "any",
                type = "boolean",
                required = false,
                description = "Return when the first target becomes idle instead of waiting for all.",
            },
            {
                name = "timeout_seconds",
                type = "number",
                required = false,
                description = "Wait timeout in seconds (default 600, max 3600).",
            },
        },
    },
    {
        name = "read_agent",
        description = "Read the latest reply, or the full transcript when all is true. Works on live sessions and archived root threads with saved snapshots. Unsent drafts stay private.",
        args = {
            {
                name = "name",
                type = "string",
                required = true,
                description = "Session name, address, session ID, token, or acp:// URI.",
            },
            {
                name = "all",
                type = "boolean",
                required = false,
                description = "Read the full transcript instead of only the latest reply.",
            },
        },
    },
    {
        name = "settle_agent",
        description = "Settle a finished thread: mark it settled in the inbox and close its session. Defaults to the calling session when name is omitted; a calling session settles after its current turn ends.",
        args = {
            {
                name = "name",
                type = "string",
                required = false,
                description = "Session name, address, session ID, or token. Omit to settle the calling session.",
            },
        },
    },
    {
        name = "stop_agent",
        description = "Stop a running worker and close its buffer.",
        args = {
            {
                name = "name",
                type = "string",
                required = true,
                description = "Session name, address, session ID, or token.",
            },
        },
    },
}

M.by_name = {}
for _, spec in ipairs(M.specs) do
    M.by_name[spec.name] = spec
end

return M
