# Completions and keymaps

## Sub-features

- Slash-command completion in the draft composer using the agent's `availableCommands` (`/plan` from the mock), shown in the completion popup (pum).
- Skill/file-style completion (`@`/`$`/`/` tokens) and pum positioning as configured in the session buffer.
- Draft editing: insert-mode editing, backspace boundaries, multiline drafts (`<C-j>` inside insert), paste behavior (`<C-v>` in draft routes to clipboard `acp-paste-clipboard`), history recall (`u` on empty draft recalls queued message).
- Buffer-local keymaps: `<Plug>(acp-*)` plugs, inline turn editing (`cc`, `i`, `<CR>` etc.), tool fold toggle on normal `<CR>`, `K` preview, `<C-c>` cancel, `<C-t>` reasoning cycle, image remove (`x`, `dd` on card rows).
- Completion popup positioning must stay attached to the typed token when the prompt line is near the bottom/edges of the window or after transcript scrolls.

## How to get to it (user POV)

1. Start `:Acp mock` and enter insert mode in the draft.
2. Type `/` (or `/pl`) and wait for the pum; `<C-n>` completes or advances, `<CR>` accepts. The mock advertises `/plan`.
3. Inspect buffer-local mappings with `:map <buffer>` or `nvim_buf_get_keymap`; they apply only in the ACP chat buffer.
4. Type multiline drafts with `<C-j>`, submit with `:w`; use `<C-v>` to paste text or an image in the draft.

## Driving it with coterie-verify

```bash
V=.agents/skills/verify-coterie/scripts/coterie-verify.sh
$V launch comp1
$V send comp1 ':Acp mock' Enter
$V wait comp1 'require("acp").info().status == "ready"' 10
$V rpc comp1 'vim.inspect(vim.tbl_map(function(m) return {lhs=m.lhs, rhs=m.rhs, mode=m.mode} end, vim.api.nvim_buf_get_keymap(0, "n")))'
$V rpc comp1 'vim.inspect(vim.tbl_map(function(m) return {lhs=m.lhs, rhs=m.rhs, mode=m.mode} end, vim.api.nvim_buf_get_keymap(0, "i")))'
$V send comp1 'i'
$V type comp1 '/'
sleep 0.4
$V rpc comp1 'vim.inspect(vim.fn.complete_info({"matches","selected","mode"}))'
$V pane comp1 /tmp/coterie-verify/comp1/evidence/slash-pum.txt
$V send comp1 C-n
$V send comp1 '<CR>'
```

(For `<CR>` acceptance the pum uses the insert-mode `<CR>` mapping; send literal `C-n` then `Enter`.)

Normal-mode tool fold toggle check: send `[[mock:tool]]` prompt, put cursor on the `<!-- [shell] ... -->` line with `$V rpc comp1 'vim.api.nvim_win_set_cursor(0, {<row>, 0})'`, then send `Enter` and capture before/after folds (`$V buf` shows folded/unfolded lines).

Paste check: `$V rpc comp1 'vim.fn.setreg("+", "pasted text")'` then in insert mode send `C-v` and verify `pasted text` lands in the draft; sending `p` in insert mode must insert literal `p` unless normal-mode `p` was used.

## Gotchas

- The pum only renders in the TUI; `complete_info` RPC gives the matches/selected index, and pane capture shows the popup position.
- The harness runs `--clean`, so `completeopt` is Neovim default; set it explicitly with `$V rpc comp1 'vim.opt.completeopt = "menuone,noselect"'` if testing default-complete behavior.
- Clipboard access in headless/tmux may lack a system clipboard provider (`+` register unavailable). Use the `*` register or a custom clipboard helper if `setreg("+", ...)` errors; the plugin's own clipboard module reads via `vim.fn.has("clipboard")`/provider.
- The mock advertises `/plan`; if you need more slash entries, start a custom scenario/agent version or drive `available_commands_update` via a scenario step. The mock's session/new result includes `availableCommands`.
- `vim.api.nvim_buf_get_keymap` returns only buffer-local maps; global Neovim maps (like `<CR>`) are intentionally not listed unless the plugin overrides them buffer-locally.
