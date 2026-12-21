-- Minimal Neovim config used by the README demo recording.
-- It is not required to use coterie.nvim; it only makes the recording pretty.

local root = vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)))
vim.opt.runtimepath:prepend(root)

vim.opt.termguicolors = true
vim.opt.background = "dark"
vim.cmd.colorscheme("catppuccin")

vim.opt.laststatus = 3
vim.opt.fillchars = "eob: "
vim.opt.showcmd = false
vim.opt.shortmess:append("I")
vim.opt.scrolloff = 3

vim.api.nvim_set_hl(0, "DemoStatusAccent", { fg = "#89b4fa", bg = "#181825", bold = true })
vim.api.nvim_set_hl(0, "DemoStatus", { fg = "#bac2de", bg = "#181825" })
vim.api.nvim_set_hl(0, "DemoStatusDim", { fg = "#6c7086", bg = "#181825" })
vim.opt.statusline = "%#DemoStatusAccent#  coterie.nvim %#DemoStatusDim#│%#DemoStatus# %f %=%#DemoStatusDim# %{&filetype}  %l:%c  "

local agent = root .. "/demo/demo_acp_agent.py"
vim.g.coterie = {
    forge = { "python3", agent, "--agent", "Forge", "--model", "forge" },
    atlas = { "python3", agent, "--agent", "Atlas", "--model", "atlas" },
}
