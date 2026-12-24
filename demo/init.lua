-- Minimal Neovim config used by the README demo recording.
-- It is not required to use coterie.nvim; it only keeps Neovim's plain default
-- colors on a screen that matches the presentation frame.

local root = vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)))
vim.opt.runtimepath:prepend(root)

vim.opt.termguicolors = true
vim.opt.background = "dark"
vim.cmd.colorscheme "default"

vim.opt.laststatus = 3
vim.opt.fillchars = "eob: "
vim.opt.showcmd = false
vim.opt.shortmess:append "I"
vim.opt.scrolloff = 3

vim.api.nvim_set_hl(0, "DemoStatusAccent", { fg = "#7cc4ff", bg = "#111c2e", bold = true })
vim.api.nvim_set_hl(0, "DemoStatus", { fg = "#e0e2ea", bg = "#111c2e" })
vim.api.nvim_set_hl(0, "DemoStatusDim", { fg = "#8f9fb8", bg = "#111c2e" })
vim.opt.statusline =
    "%#DemoStatusAccent#  coterie.nvim %#DemoStatusDim#│%#DemoStatus# %f %=%#DemoStatusDim# %{&filetype}  %l:%c  "

local agent = root .. "/demo/demo_acp_agent.py"
vim.g.coterie = {
    ["agent-a"] = { "python3", agent, "--agent", "Agent A" },
    ["agent-b"] = { "python3", agent, "--agent", "Agent B" },
}
