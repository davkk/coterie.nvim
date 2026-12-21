std = "luajit"
read_globals = { "vim" }
globals = { "vim.b", "vim.bo", "vim.wo" }

-- StyLua handles line wrapping.
max_line_length = false

-- Repository-specific checks (harness names, class field limits):
-- run `lua scripts/lint.lua`.
