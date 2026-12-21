local M = {}

---@alias Coterie.Status "idle" | "starting" | "loading" | "ready" | "busy" | "requires_action" | "unknown" | "error" | "dead"

---@class Coterie.Attachment
---@field mime string
---@field data string Base64-encoded image.
---@field raw? string
---@field bytes? integer
---@field thumbnail? boolean

---@class Coterie.Prompt
---@field text string
---@field attachments? Coterie.Attachment[]
---@field steer_state? "pending" | "inflight"
---@field delivered? boolean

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

---@return Coterie.State
function M.new()
    ---@class Coterie.State : Coterie.Transport
    ---@field token string Stable Coterie buffer identity.
    ---@field session_id? string Assigned by the active harness.
    ---@field buf? integer
    ---@field host_win? integer
    ---@field cmd? string[]
    ---@field cwd? string
    ---@field name? string
    ---@field harness? string
    ---@field root? string
    ---@field root_prefix? string
    ---@field switching? Coterie.Connection
    ---@field mcp_servers? table[]
    ---@field view? table
    ---@field _on_change? fun(state?: Coterie.State)
    ---@field exit_failed? boolean
    ---@field status Coterie.Status
    ---@field conn "idle" | "starting" | "loading" | "configuring" | "ready" | "error" | "dead"
    ---@field turn "idle" | "running" | "cancelling"
    ---@field editor "composer" | "inline_edit" | "rewinding"
    ---@field agent_info? { name: string, version?: string, title?: string }
    ---@field agent_capabilities? Coterie.Capabilities
    ---@field read_only? boolean
    ---@field verbosity? Coterie.Verbosity
    ---@field show_diffs? boolean
    ---@field prompt_queue Coterie.Prompt[]
    ---@field steering_supported? boolean
    ---@field steer_inflight? Coterie.Prompt
    ---@field attachments Coterie.Attachment[]
    ---@field turn_prompt? table
    ---@field prompt_suggestions? table
    ---@field last_thought? string
    ---@field plans? table<string, table>
    ---@field session_messages? table<string, table>
    ---@field conversation? table
    ---@field archived? table[]
    ---@field replayed? boolean
    ---@field _question_manager? Coterie.QuestionManager
    ---@field activity_timer? uv.uv_timer_t
    ---@field parent_controller? Coterie.Session
    ---@field parent_token? string
    ---@field children table<string, Coterie.Session>
    ---@field child_uri? string
    ---@field subagent_state? string
    ---@field subagent_description? string
    ---@field subagent_stop_reason? string
    ---@field subagent_error? string
    ---@field subagent_capabilities? table
    ---@field subagent_usage? table
    ---@field agent_count? integer
    ---@field agent_alert? string
    ---@field _winbar_dirty? boolean
    ---@field _fold_sig? string
    ---@field fold_refresh_pending? boolean
    ---@field separator? table
    ---@field stream? table
    ---@field buf_ready? integer
    ---@field adopt_existing_buf? boolean
    ---@field internal_write? integer
    ---@field normal_cursor_row? integer
    ---@field draft_bounds? integer[]
    ---@field shadow_lines? string[]
    ---@field insert_queue? Coterie.Prompt
    ---@field inline_edit? Coterie.InlineEdit
    ---@field rewind_pending? { cursor_id: string, rewound_to?: string }
    ---@field pending_reject? table
    ---@field undoing_draft? boolean
    ---@field undoing_inline? boolean
    ---@field undo_inline_delta? integer
    ---@field last_undo_seq? integer
    ---@field reveal_attachments_win? integer
    ---@field preview? { win: integer, buf: integer, source_win?: integer, anchor?: integer[], block?: table, img_id?: integer }
    local state = {
        job = nil,
        buf = nil,
        host_win = nil,
        composer_mark = nil,
        card_mark = nil,
        image_geometry = nil,
        cmd = nil,
        cwd = nil,
        status = "idle",
        conn = "idle",
        turn = "idle",
        editor = "composer",
        session_id = nil,
        session_title = nil,
        agent_info = nil,
        blocks = {},
        regions = {},
        cursors = {},
        tools = {},
        pending = {},
        next_id = 0,
        prompt_queue = {},
        steer_inflight = nil,
        undo_floor = 0,
        render_undo = {},
        prompt_in_flight = false,
        render_pending = false,
        render_dirty = false,
        stderr = {},
        attachments = {},
        agent_capabilities = nil,
        image_lines = {},
        image_cards = {},
        drawn_images = {},
        preview = nil,
        img_supported = nil,
        pending_rows = {},
        inline_edit = nil,
        focus_draft_after_render = nil,
        rendering = false,
        rewind_pending = nil,
        image_refresh_pending = false,
        activity = nil,
        activity_timer = nil,
        activity_frame = 0,
        turn_seq = 0,
        plan_block = nil,
        config_options = {},
        slash_items = {},
        config_seq = 0,
        loading = false,
        name = nil,
        harness = nil,
        token = M.next_token(),
        external = false,
        parent_session_id = nil,
        parent_address = nil,
        depth = 0,
        children = {},
        usage = nil,
        background_tasks = {},
        async_tasks = {},
        compactions = {},
        preferred_win = nil,
        closed_blocks = {},
        updated_at = os.time(),
        started_at = os.time(),
        turn_model_value = nil,
        turn_model_label = nil,
        turn_effort_value = nil,
        turn_effort_label = nil,
        bg_timer = nil,
    }
    return state
end

return M
