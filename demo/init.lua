-- Minimal Neovim config used by the README demo recording.
-- It is not required to use coterie.nvim; it only loads the plugin with
-- Neovim's default colorscheme and the demo ACP agent.

local root = vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)))
vim.opt.runtimepath:prepend(root)

vim.opt.termguicolors = true
vim.opt.background = "dark"
vim.cmd.colorscheme "default"

vim.opt.laststatus = 3
vim.opt.fillchars = "eob: "
vim.opt.shortmess:append "I"
vim.opt.scrolloff = 3
vim.keymap.set("n", "<C-l>", "<cmd>nohlsearch<CR>")

local agent = root .. "/demo/demo_acp_agent.py"
vim.g.coterie = {
    ["agent-a"] = { "python3", agent, "--agent", "Agent A" },
    ["agent-b"] = { "python3", agent, "--agent", "Agent B" },
}
