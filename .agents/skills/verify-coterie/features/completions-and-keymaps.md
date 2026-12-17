# Completions and keymaps

## Sub-features

- Slash-command completion in the draft composer using the agent's `availableCommands` (`/plan` from the mock), shown in the completion popup (pum).
- Skill/file-style completion (`@`/`$`/`/` tokens) and pum positioning as configured in the session buffer.
- Draft editing: insert-mode editing, backspace boundaries, multiline drafts (`<C-j>` inside insert), native paste/visual keys (no `<C-v>` override; use `<Plug>(acp-paste-clipboard)` / `<Plug>(acp-paste-image)` to paste clipboard content or an image), native undo (`u`) in draft/inline edit, queued-message recall via `<Plug>(acp-recall-queued)` or `i` on the queued row. Pending steering rows reject edit/recall with a notice until the steer request settles; fallback rows become normal editable queue rows.
- Inline edit cue: editing a past sent user row or a queued row renders a virtual line `[Editing message · :w save · Esc cancel]` directly above the edited block (or below it when editing the first buffer line, since Neovim clips `virt_lines_above` on line 1) plus a subtle `AcpEdit` line highlight, using the `acp_edit` extmark namespace. Raw buffer lines stay unchanged; the cue follows edits and clears on Esc, submit, render, or cleanup.
- Buffer-local keymaps: `<Plug>(acp-*)` plugs, inline turn editing (`cc`, `i`, etc.), native folds via `za`/`zo`/`zc` (normal `<CR>` is not remapped), `K` preview, `<C-c>` cancel, reasoning cycle via `<Plug>(acp-cycle-reasoning)` / `:Acp effort`, image remove (`x`, `dd` on card rows).
- Completion popup positioning must stay attached to the typed token when the prompt line is near the bottom/edges of the window or after transcript scrolls.

## How to get to it (user POV)

1. Start `:Acp mock` and enter insert mode in the draft.
2. Type `/` (or `/pl`) and wait for the pum; `<C-n>` completes or advances, `<CR>` accepts. The mock advertises `/plan`.
3. Inspect buffer-local mappings with `:map <buffer>` or `nvim_buf_get_keymap`; they apply only in the ACP chat buffer.
4. Type multiline drafts with `<C-j>`, submit with `:w`; use `<Plug>(acp-paste-clipboard)` or `<Plug>(acp-paste-image)` to paste text or an image in the draft. `<C-v>` is left native under the cursor.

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

Normal-mode tool fold check: send a prompt whose scenario emits at least 5 `tool_call` updates in one run (the hidden tool rows fold under the summary comment, e.g. `<!-- 5 execute -->`), put cursor on that summary line with `$V rpc comp1 'vim.api.nvim_win_set_cursor(0, {<row>, 0})'`, send `Enter` and verify the fold stays closed (native cursor movement), then send `za` and verify the fold opens.

Paste check: `$V rpc comp1 'vim.fn.setreg("+", "pasted text")'` then in insert mode `<Plug>(acp-paste-clipboard>` pastes `pasted text` into the draft; `<C-v>` in normal mode enters native visual-block mode and in insert mode acts as native literal-next. Sending `p` in insert mode inserts literal `p`.

Inline edit cue check (queued row): create `/tmp/coterie-verify/comp1/scenarios/slow.json` with `[{"sleep_ms": 3000}, {"update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "late reply"}}}]`; send `[[mock:slow]] first`, immediately send `second` while busy so the second prompt is queued, put cursor on the queued row and press `i` (or `<Plug>(acp-edit-turn)`). Capture pane/buffer/extmarks (`nvim_buf_get_extmarks(0, ns_id, 0, -1, {details=true})`) showing the `[Editing message · :w save · Esc cancel]` virtual cue above the edited lines; press Esc and confirm the cue and `AcpEdit` highlights are gone while the buffer lines are unchanged.

Past sent row cue: `acp_rewind.supported` requires cmd basename `opencode` with second arg `acp` and `sessionCapabilities.resume` (the mock advertises resume but its script basename is not `opencode`). In a fresh verify-style instance set `vim.g.coterie = { opencode = { "<wrapper>", "acp" } }` where `<wrapper>` is `/tmp/.../opencode` shell script `#!/bin/sh
exec python3 <repo>/.agents/skills/verify-coterie/scripts/mock_acp_agent.py "$@"`, run `:Acp opencode`, send a prompt, wait for completion, press `i` on the completed user row, capture the cue above it, and press Esc to cancel. Do not submit (that would invoke the real `opencode api` CLI).

## Gotchas

- The pum only renders in the TUI; `complete_info` RPC gives the matches/selected index, and pane capture shows the popup position.
- The harness runs `--clean`, so `completeopt` is Neovim default; set it explicitly with `$V rpc comp1 'vim.opt.completeopt = "menuone,noselect"'` if testing default-complete behavior.
- Clipboard access in headless/tmux may lack a system clipboard provider (`+` register unavailable). Use the `*` register or a custom clipboard helper if `setreg("+", ...)` errors; the plugin's own clipboard module reads via `vim.fn.has("clipboard")`/provider.
- The mock advertises `/plan`; if you need more slash entries, start a custom scenario/agent version or drive `available_commands_update` via a scenario step. The mock's session/new result includes `availableCommands`.
- `vim.api.nvim_buf_get_keymap` returns only buffer-local maps; global Neovim maps (like `<CR>`) are intentionally not listed unless the plugin overrides them buffer-locally.
