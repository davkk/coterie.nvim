local M = {}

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

function M.new()
    return {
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
end

return M
