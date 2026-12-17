-- Run from the repo root: nvim --headless -u NONE -l tests/acp-client-meta.lua
vim.opt.rtp:prepend "."

local new_session = require("acp.session").new_session
local meta = { example = { enabled = true } }
vim.g.coterie = {
    extended = { cmd = { "mock-agent", "acp" }, client_meta = meta },
    legacy = { "other-agent", "acp" },
    string = "string-agent acp",
}

local command, capabilities
vim.fn.jobstart = function(cmd)
    command = cmd
    return 1
end
vim.fn.jobstop = function() end
vim.fn.chansend = function(_, data)
    local request = vim.json.decode(data)
    assert(request.method == "initialize")
    capabilities = request.params.clientCapabilities
    return #data
end

local function check(opts, expected_cmd, expected_meta)
    local session = new_session()
    opts.show = false
    opts.on_init = function() end
    assert(session.start(opts))
    assert(vim.deep_equal(command, expected_cmd), vim.inspect(command))
    assert(vim.deep_equal(capabilities._meta, expected_meta), vim.inspect(capabilities))
    assert(capabilities.session and capabilities.subagents and capabilities.plan)
    session.stop()
end

check({ harness = "extended" }, { "mock-agent", "acp" }, meta)
check({ cmd = { "mock-agent", "acp" } }, { "mock-agent", "acp" }, meta)
check({ harness = "legacy" }, { "other-agent", "acp" }, nil)
check({ harness = "string" }, { "string-agent", "acp" }, nil)
check({ cmd = { "unknown", "acp" } }, { "unknown", "acp" }, nil)

vim.g.coterie = vim.tbl_extend("force", vim.g.coterie, { alias = { "mock-agent", "acp" } })
check({ cmd = { "mock-agent", "acp" } }, { "mock-agent", "acp" }, nil)
check({ harness = "extended" }, { "mock-agent", "acp" }, meta)
