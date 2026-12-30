-- Minimal monochrome Neovim config used by the README demo recording.
-- It is not required to use coterie.nvim; it only keeps the recording in
-- plain white-on-black terminal colors.

local root = vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)))
vim.opt.runtimepath:prepend(root)

vim.opt.termguicolors = true
vim.opt.background = "dark"
vim.cmd.colorscheme "default"

local function hi(groups, spec)
    if type(groups) == "string" then groups = { groups } end
    for _, group in ipairs(groups) do
        vim.api.nvim_set_hl(0, group, spec)
    end
end

hi({ "Normal", "NormalNC" }, { fg = "#e8e8e8", bg = "#000000" })
hi({ "NormalFloat", "Pmenu" }, { fg = "#f2f2f2", bg = "#111111" })
hi({ "FloatBorder", "FloatTitle" }, { fg = "#666666", bg = "#111111" })
hi({ "CursorLine", "AcpUser" }, { fg = "#ffffff", bg = "#161616" })
hi("CursorColumn", { bg = "#101010" })
hi("ColorColumn", { bg = "#101010" })
hi({ "Visual", "Search", "CurSearch", "IncSearch" }, { fg = "#000000", bg = "#f2f2f2" })
hi("MatchParen", { fg = "#ffffff", bg = "#333333", bold = true })
hi({ "StatusLine", "StatusLineNC" }, { fg = "#000000", bg = "#f2f2f2" })
hi("WinBar", { fg = "#e8e8e8", bg = "#000000" })
hi("WinBarNC", { fg = "#8a8a8a", bg = "#000000" })
hi({ "WinSeparator", "VertSplit", "NonText" }, { fg = "#3a3a3a", bg = "#000000" })
hi({ "EndOfBuffer", "LineNr", "SignColumn", "FoldColumn" }, { fg = "#555555", bg = "#000000" })
hi("CursorLineNr", { fg = "#ffffff", bg = "#161616", bold = true })
hi("Folded", { fg = "#9a9a9a", bg = "#0d0d0d" })
hi("Comment", { fg = "#7a7a7a" })
hi({ "String", "Character" }, { fg = "#f2f2f2" })
hi({ "Number", "Float", "Boolean", "Constant" }, { fg = "#d6d6d6" })
hi({ "Function", "Keyword", "Statement", "Conditional", "Repeat", "Operator" }, { fg = "#ffffff" })
hi({ "Type", "StorageClass", "Structure", "Typedef" }, { fg = "#d0d0d0" })
hi({ "Special", "SpecialChar", "Debug", "Tag", "Delimiter" }, { fg = "#c4c4c4" })
hi({ "PreProc", "Include", "Define", "Macro", "PreCondit" }, { fg = "#dcdcdc" })
hi("Title", { fg = "#ffffff", bold = true })
hi({ "Error", "ErrorMsg" }, { fg = "#000000", bg = "#f2f2f2", bold = true })
hi({ "WarningMsg", "ModeMsg", "MoreMsg", "Question" }, { fg = "#e0e0e0" })
hi("Directory", { fg = "#e0e0e0" })
hi("Todo", { fg = "#000000", bg = "#f2f2f2", bold = true })
hi("Underlined", { fg = "#ffffff", underline = true })
hi("Ignore", { fg = "#555555" })
hi("PmenuSel", { fg = "#000000", bg = "#f2f2f2" })
hi("PmenuSbar", { bg = "#222222" })
hi("PmenuThumb", { bg = "#777777" })
hi("QuickFixLine", { fg = "#ffffff", bg = "#1a1a1a" })
hi({ "DiagnosticError", "DiagnosticWarn", "DiagnosticInfo", "DiagnosticHint", "DiagnosticOk" }, { fg = "#e8e8e8" })
hi("DiffAdd", { fg = "#ffffff", bg = "#1a1a1a" })
hi("DiffDelete", { fg = "#7a7a7a", bg = "#0a0a0a" })
hi("DiffChange", { fg = "#d8d8d8", bg = "#141414" })
hi("DiffText", { fg = "#ffffff", bg = "#2a2a2a", bold = true })
for _, group in ipairs {
    "diffAdded",
    "diffRemoved",
    "diffChanged",
    "diffFile",
    "diffNewFile",
    "diffOldFile",
    "diffIndexLine",
    "diffLine",
} do
    vim.api.nvim_set_hl(0, group, { fg = "#d8d8d8", bg = "#000000" })
end
vim.api.nvim_set_hl(0, "diffAdded", { fg = "#ffffff", bg = "#1a1a1a" })
vim.api.nvim_set_hl(0, "diffRemoved", { fg = "#808080", bg = "#0a0a0a" })
vim.api.nvim_set_hl(0, "diffChanged", { fg = "#e8e8e8", bg = "#141414" })
hi({ "Added", "Changed", "Removed" }, { fg = "#e0e0e0", bg = "#111111" })
hi({ "AcpRule", "AcpActivity" }, { fg = "#555555", bg = "#000000" })
hi("AcpHint", { fg = "#777777", bg = "#000000" })
hi("AcpUser", { fg = "#ffffff", bg = "#161616" })
hi("AcpAttachment", { fg = "#ffffff", underline = true })
hi("AcpSkill", { fg = "#ffffff", bold = true })
hi("AcpLink", { fg = "#ffffff", underline = true })

vim.opt.laststatus = 3
vim.opt.fillchars = "eob: "
vim.opt.showcmd = false
vim.opt.shortmess:append "I"
vim.opt.scrolloff = 3
vim.opt.cursorline = false

hi("DemoStatusAccent", { fg = "#000000", bg = "#f2f2f2", bold = true })
hi("DemoStatus", { fg = "#f2f2f2", bg = "#000000" })
hi("DemoStatusDim", { fg = "#8a8a8a", bg = "#000000" })
vim.opt.statusline =
    "%#DemoStatusAccent#  coterie.nvim %#DemoStatusDim#│%#DemoStatus# %f %=%#DemoStatusDim# %{&filetype}  %l:%c  "

local function style_winbar()
    hi("AcpWinbarIdle", { fg = "#a0a0a0", bg = "#000000", bold = false })
    hi("AcpWinbarBusy", { fg = "#ffffff", bg = "#000000", bold = true })
    hi("AcpWinbarAlert", { fg = "#000000", bg = "#f2f2f2", bold = true })
    hi(
        { "AcpWinbarQueue", "AcpWinbarSteer", "AcpWinbarModel", "AcpWinbarEffort", "AcpWinbarContext", "AcpWinbarSep" },
        { fg = "#cfcfcf", bg = "#000000", bold = false }
    )
    hi("AcpWinbarEdit", { fg = "#000000", bg = "#f2f2f2", bold = true })
    hi("AcpWinbarQuestion", { fg = "#000000", bg = "#f2f2f2", bold = true })
end

local ok, winbar = pcall(require, "acp.winbar")
if ok then
    local render, activity = winbar.render, winbar.activity
    local wb = winbar --[[@as any]]
    wb.render = function(...)
        local out = render(...)
        style_winbar()
        return out
    end
    wb.activity = function(...)
        local first, second = activity(...)
        style_winbar()
        return first, second
    end
    style_winbar()
end

local agent = root .. "/demo/demo_acp_agent.py"
vim.g.coterie = {
    ["agent-a"] = { "python3", agent, "--agent", "Agent A" },
    ["agent-b"] = { "python3", agent, "--agent", "Agent B" },
}
