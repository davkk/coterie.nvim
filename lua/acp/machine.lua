local M = {}

---@param state Coterie.State
local function sync(state)
    local conn = state.conn or "idle"
    local turn = state.turn or "idle"
    local status
    if conn == "dead" then
        status = "dead"
    elseif conn == "error" then
        status = "error"
    elseif conn == "idle" then
        status = "idle"
    elseif conn == "starting" then
        status = "starting"
    elseif conn == "loading" or conn == "configuring" then
        status = "loading"
    elseif conn == "ready" then
        if state.read_only then
            local sub = state.subagent_state
            if sub == "requires_action" then
                status = "requires_action"
            elseif sub == "unknown" then
                status = "unknown"
            elseif sub == "running" then
                status = "busy"
            else
                status = (turn == "running" or turn == "cancelling") and "busy" or "ready"
            end
        else
            status = (turn == "running" or turn == "cancelling") and "busy" or "ready"
        end
    else
        status = state.status or "idle"
    end
    state.status = status
    state.loading = conn == "loading" or conn == "configuring"
    state.prompt_in_flight = turn == "running" or turn == "cancelling"
    if state._on_change then state._on_change(state) end
end

---@alias Coterie.Event
---| "start"
---| "fail"
---| "exit"
---| "stop"
---| "attach_start"
---| "attach_ok"
---| "session_created"
---| "configure_done"
---| "child_attach"
---| "subagent"
---| "prompt_start"
---| "prompt_done"
---| "cancel_requested"
---| "edit_start"
---| "edit_cancel"
---| "rewind_start"
---| "rewind_done"

---@type table<Coterie.Event, fun(state: Coterie.State)>
local TRANSITIONS = {
    start = function(state)
        state.conn = "starting"
        state.turn = "idle"
        state.editor = "composer"
        state.subagent_state = nil
        state.subagent_stop_reason = nil
    end,
    fail = function(state)
        state.conn = "error"
    end,
    exit = function(state)
        state.conn = "dead"
        state.turn = "idle"
        state.editor = "composer"
        state.rewind_pending = nil
    end,
    stop = function(state)
        state.conn = "dead"
        state.turn = "idle"
        state.editor = "composer"
        state.rewind_pending = nil
    end,
    attach_start = function(state)
        state.conn = "loading"
        state.turn = "idle"
        state.editor = "composer"
    end,
    attach_ok = function(state)
        state.conn = "ready"
        state.turn = "idle"
    end,
    session_created = function(state)
        state.conn = "configuring"
        state.turn = "idle"
    end,
    configure_done = function(state)
        if state.conn == "configuring" or state.conn == "ready" or state.conn == "loading" then
            state.conn = "ready"
        end
    end,
    prompt_start = function(state)
        if state.turn == "idle" then state.turn = "running" end
    end,
    prompt_done = function(state)
        state.turn = "idle"
    end,
    cancel_requested = function(state)
        if state.turn == "running" then state.turn = "cancelling" end
    end,
    child_attach = function(state)
        state.conn = "ready"
        state.turn = "idle"
        state.editor = "composer"
    end,
    subagent = function() end,
    edit_start = function(state)
        state.editor = "inline_edit"
    end,
    edit_cancel = function(state)
        state.editor = "composer"
    end,
    rewind_start = function(state)
        state.editor = "rewinding"
    end,
    rewind_done = function(state)
        state.editor = state.inline_edit and "inline_edit" or "composer"
    end,
}

---@param state Coterie.State
---@param event Coterie.Event
function M.dispatch(state, event, _)
    local apply = TRANSITIONS[event]
    if not apply then error("unknown ACP machine event: " .. tostring(event)) end
    apply(state)
    sync(state)
    return true
end

---@param state Coterie.State
function M.sync(state)
    sync(state)
end

---@param state Coterie.State
function M.is_ready(state)
    return state.conn == "ready"
end

---@param state Coterie.State
function M.is_idle_turn(state)
    return state.turn == "idle"
end

return M
