local M = {}

---@alias Coterie.Status "idle" | "starting" | "loading" | "ready" | "busy" | "requires_action" | "unknown" | "error" | "dead"

---@class Coterie.Attachment
---@field mime string
---@field data string Base64-encoded image.
---@field raw? string
---@field bytes? integer

---@class Coterie.TurnReply
---@field revision integer
---@field text? string
---@field done? boolean
---@field error? string

---@class Coterie.Prompt
---@field text string
---@field attachments? Coterie.Attachment[]
---@field steer_state? "pending" | "inflight"
---@field delivered? boolean
---@field from_agent? string
---@field reply? Coterie.TurnReply
---@field reply_revision? integer
---@field on_steer_settled? fun(outcome: "steered"|"sent"|"queued")
---@field block? table

---@class Coterie.InlineEdit
---@field block? table
---@field queue_item? Coterie.Prompt
---@field lines string[]
---@field original string
---@field attachments? Coterie.Attachment[]
---@field first? integer
---@field nlines integer
---@field range? table
---@field undo_floor integer
---@field queued_rewind? boolean
---@field changed? boolean
---@field attachments_changed? boolean

---@class Coterie.Capabilities
---@field loadSession? boolean
---@field promptCapabilities? { image?: boolean }
---@field sessionCapabilities? { list?: table, resume?: table, close?: table|boolean, systemPrompt?: table }

local session_token_seq = 0

function M.next_token()
    session_token_seq = session_token_seq + 1
    local uv = vim.uv or vim.loop
    local seed = table.concat({
        tostring(vim.fn.getpid()),
        tostring(uv.hrtime()),
        tostring(os.time()),
        tostring(session_token_seq),
    }, ":")
    return vim.fn.sha256(seed):sub(1, 12)
end

---@class Coterie.Transcript
---@field blocks table[]
---@field cursors table<string, table>
---@field tools table<string, table>
---@field terminals table<string, string[]>
---@field plans table<string, table>
---@field session_messages table<string, table>
---@field compactions table<string, table>
---@field background_tasks table<table, boolean>
---@field async_tasks table<string, table>
---@field turn_prompt? table
---@field turn_reply? Coterie.TurnReply
---@field pending_worker_links? Coterie.WorkerLink[]

-- Indexes and cursors reference live blocks. Replace them together, leaving
-- archived segments, the draft and the session identity alone.
---@param state Coterie.State
---@param blocks? table[]
function M.reset_transcript(state, blocks)
    state.transcript = {
        blocks = blocks or {},
        cursors = {},
        tools = {},
        terminals = {},
        plans = {},
        session_messages = {},
        compactions = {},
        background_tasks = {},
        async_tasks = {},
    }
    state.children = {}
    state.usage = nil
    state.steer_inflight = nil
    state.turn_seq = 0
    state.turn_model_value = nil
    state.turn_effort_value = nil
    state.config_options = {}
    state.config_seq = 0
    state.slash_items = {}
end

---@return Coterie.State
function M.new()
    ---@class Coterie.State
    ---@field token string Stable Coterie buffer identity.
    ---@field session_id? string Assigned by the active harness.
    ---@field session_title? string
    ---@field name? string
    ---@field harness? string
    ---@field cmd? string[]
    ---@field cwd? string
    ---@field root? string
    ---@field root_prefix? string
    ---@field connection? Coterie.Connection Shared with built-in child sessions.
    ---@field switching? Coterie.Connection
    ---@field handoff? table
    ---@field mcp_servers? table[]
    ---@field view? table
    ---@field _on_change? fun(state?: Coterie.State)
    ---@field exit_failed? boolean
    ---@field status Coterie.Status
    ---@field conn "idle" | "starting" | "loading" | "configuring" | "ready" | "error" | "dead"
    ---@field turn "idle" | "running" | "cancelling"
    ---@field editor "composer" | "inline_edit" | "rewinding"
    ---@field activity? string
    ---@field agent_info? { name: string, version?: string, title?: string }
    ---@field agent_capabilities? Coterie.Capabilities
    ---@field read_only? boolean
    ---@field verbosity? Coterie.Verbosity
    ---@field show_diffs? boolean
    ---@field prompt_queue Coterie.Prompt[]
    ---@field guide_pointer_pending? boolean
    ---@field steering_supported? boolean
    ---@field steer_inflight? Coterie.Prompt
    ---@field attachments Coterie.Attachment[]
    ---@field conversation? table
    ---@field archived? table[]
    ---@field transcript Coterie.Transcript
    ---@field usage? table
    ---@field turn_seq integer
    ---@field turn_model_value? string|number|boolean
    ---@field turn_effort_value? string|number|boolean
    ---@field config_options table[]
    ---@field config_seq integer
    ---@field slash_items table[]
    ---@field replayed? boolean
    ---@field _question_manager? Coterie.QuestionManager
    ---@field parent_controller? Coterie.Session
    ---@field parent_token? string
    ---@field parent_session_id? string
    ---@field parent_address? string
    ---@field children table<string, Coterie.Session?>
    ---@field child_uri? string
    ---@field subagent_state? string
    ---@field subagent_description? string
    ---@field subagent_stop_reason? string
    ---@field subagent_error? string
    ---@field subagent_capabilities? table
    ---@field buf? integer
    ---@field host_win? integer
    ---@field composer_mark? integer
    ---@field card_mark? integer
    ---@field _fold_sig? string
    ---@field internal_write? integer
    ---@field draft_bounds? integer[]
    ---@field shadow_lines? string[]
    ---@field inline_edit? Coterie.InlineEdit
    ---@field rewind_pending? { cursor_id: string, rewound_to?: string, target?: table }
    local state = {
        token = M.next_token(),
        status = "idle",
        conn = "idle",
        turn = "idle",
        editor = "composer",
        prompt_queue = {},
        prompt_in_flight = false,
        loading = false,
        attachments = {},
        regions = {},
        pending_rows = {},
        rendering = false,
        depth = 0,
        updated_at = os.time(),
        started_at = os.time(),
    }
    M.reset_transcript(state)
    return state
end

return M
