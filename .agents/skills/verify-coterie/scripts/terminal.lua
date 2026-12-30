local api, fn = vim.api, vim.fn
local run = vim.env.COTERIE_VERIFY_RUN
local function resize(width, height)
    api.nvim_set_option_value("columns", width, {})
    api.nvim_set_option_value("lines", height, {})
end
vim.cmd "set laststatus=0 cmdheight=0"
resize(140, 45)

for key in pairs(fn.environ()) do
    if key:match "^COTERIE_" and key ~= "COTERIE_REPO" and key ~= "COTERIE_MOCK" then
        fn.setenv(key, vim.NIL --[[@as string]])
    end
end

local job = fn.jobstart({
    vim.v.progpath,
    "--clean",
    "-i",
    "NONE",
    "--listen",
    run .. "/nvim.sock",
    "--cmd",
    "lua vim.opt.rtp:prepend(vim.env.COTERIE_REPO)",
    "--cmd",
    "lua vim.g.coterie = { mock = { 'python3', vim.env.COTERIE_MOCK } }",
}, {
    term = true,
    env = { NVIM = "", NVIM_LISTEN_ADDRESS = "" },
    on_exit = function()
        vim.schedule(function() vim.cmd "qa!" end)
    end,
})
assert(job > 0, "could not start the Neovim TUI")
vim.bo.scrollback = 0
local buf = api.nvim_get_current_buf()

_G.terminal = {
    send = function(bytes) api.nvim_chan_send(job, bytes) end,
    resize = resize,
    pane = function()
        local rows = api.nvim_buf_get_lines(buf, 0, -1, false)
        for i, row in ipairs(rows) do
            rows[i] = row:gsub(" +$", "")
        end
        return table.concat(rows, "\n")
    end,
    stop = function() fn.jobstop(job) end,
}
fn.serverstart(run .. "/terminal.sock")
