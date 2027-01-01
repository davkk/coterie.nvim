local M = {}

function M.initialize(info, meta)
    return {
        protocolVersion = 2,
        info = info,
        capabilities = {
            _meta = meta,
            elicitation = { form = vim.empty_dict() },
            session = {
                promptSuggestions = vim.empty_dict(),
                rewind = vim.empty_dict(),
            },
        },
    }
end

function M.normalize(result)
    local caps = type(result.capabilities) == "table" and result.capabilities or {}
    local session = type(caps.session) == "table" and caps.session or {}
    local prompt = type(session.prompt) == "table" and session.prompt or {}
    result.agentInfo = result.info
    result.agentCapabilities = {
        _meta = caps._meta,
        promptCapabilities = { image = type(prompt.image) == "table" },
        sessionCapabilities = {
            list = {},
            resume = {},
            close = {},
            fork = session.fork,
            systemPrompt = session.systemPrompt,
        },
    }
end

local function finish(conn, turn)
    if not turn.id or not turn.idle then return end
    conn.prompt = nil
    local idle = turn.idle
    turn.done(type(idle.error) == "table" and idle.error or nil, idle)
end

-- The prompt response acknowledges insertion. Only the idle update ends the turn.
function M.prompt(state, params, done, handle_update)
    local conn = state.connection
    local turn = { session_id = params.sessionId, done = done, deferred = {} }
    conn.prompt = turn
    return require("acp.transport").request(conn, "session/prompt", params, function(err, result)
        if state.connection ~= conn or conn.prompt ~= turn then return end
        if type(err) == "table" and err.code == -32800 then
            conn.prompt = nil
            return done(nil, { stopReason = "cancelled" })
        end
        local id = type(result) == "table" and result.messageId
        if err or type(id) ~= "string" or id == "" then
            conn.prompt = nil
            return done(err or { message = "Missing prompt message ID" })
        end
        turn.id = id
        local block = state.transcript.turn_prompt
        if block then block.message_id = id end
        for _, event in ipairs(turn.deferred) do
            handle_update(event)
        end
        turn.deferred = nil
        finish(conn, turn)
    end)
end

local function terminal_output(transcript, update)
    local id = update.terminalId
    if type(id) ~= "string" then return end
    local output = update.output
    local data = type(output) == "table" and output.data or update.data
    if type(data) ~= "string" then return end
    local ok, text = pcall(vim.base64.decode, data)
    if not ok then return end
    local chunks = transcript.terminals[id]
    if not chunks or update.sessionUpdate == "terminal_update" then
        chunks = {}
        transcript.terminals[id] = chunks
    end
    chunks[#chunks + 1] = text
end

function M.consume(state, params)
    local conn = state.connection
    local update = params.update
    local kind = update.sessionUpdate
    if kind == "terminal_update" or kind == "terminal_output_chunk" then
        terminal_output(state.transcript, update)
        return true
    end
    if kind == "replay_complete" or kind == "token_usage" or kind == "agent_thought" then return true end
    local turn = conn.prompt
    if not turn or turn.session_id ~= params.sessionId then return false end
    if kind == "state_update" then
        if update.state == "running" or update.state == "requires_action" then
            turn.started = true
            turn.idle = nil
        elseif update.state == "idle" and (turn.started or turn.id or type(update.stopReason) == "string") then
            turn.idle = update
            finish(conn, turn)
        end
        return true
    end
    local user = kind == "user_message_chunk" or kind == "user_message"
    if not turn.id and (user or kind == "cursor_update") then
        -- The echo and its rewind point can both arrive before the assigned ID.
        table.insert(turn.deferred, params)
        return true
    end
    return user and turn.id == update.messageId
end

return M
