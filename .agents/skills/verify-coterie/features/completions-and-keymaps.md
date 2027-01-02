# Completions and keymaps

## Sub-features

- Slash-command completion in the draft composer using the agent's `availableCommands` (`/plan` from the mock), shown in the completion popup (pum), once the session has connected (after the first sent prompt).
- Skill/file-style completion (`@`/`$`/`/` tokens) and pum positioning as configured in the session buffer. Skill tokens and `acp://` thread links keep their custom highlights (`AcpSkill`, `AcpLink`) in the draft, during inline edits, and on sent user message lines.
- Draft editing: insert-mode editing, backspace boundaries, multiline drafts (`<C-j>` inside insert), native paste/visual keys (no `<C-v>` override; use `<Plug>(acp-paste-clipboard)` / `<Plug>(acp-paste-image)` to paste clipboard content or an image), native undo (`u`) in draft/inline edit, queued-message recall via `<Plug>(acp-recall-queued)` or `i` on the queued row. Pending steering rows reject edit/recall with a notice until the steer request settles; fallback rows become normal editable queue rows.
- Image attachments follow the active target: paste on a queued row, or while inline-editing a queued or sent message, to attach the image there. Cancelling an inline edit discards edit-only attachments; `x`/`dd` on a card removes it from the queued or edited message. Visual `d`/`x` over a whole queued message in visual-line, visual-block, or charwise mode (selection covering the full span, or reaching from its text into its cards) deletes the queued item as a whole, text plus attachments; partial text selections keep the lazy inline-edit path. Pending steering rows reject the delete until they settle.
- Buffer-local keymaps: `<Plug>(acp-*)` plugs, inline turn editing (`i`, `a`, `A`, `I`, `o`, `O` on past/queued messages keep the cursor in the message and open raw editing instead of jumping to the draft), native folds via `za`/`zo`/`zc` (normal `<CR>` is not remapped), `K` preview, `<C-c>` leaves inline editing, closes previews, or cancels an active question before falling back to interrupting a running turn (`<Esc>` has no buffer-local mapping and stays fully native), reasoning cycle via `<Plug>(acp-cycle-reasoning)` / `:Coterie effort`, image remove (`x`, `dd` on card rows).
- Mapping hooks: `<Plug>(acp-cancel-edit)`, `<Plug>(acp-rewind)`, `<Plug>(acp-focus-draft)`, `<Plug>(acp-prev-user)`, `<Plug>(acp-next-user)`, `<Plug>(acp-prev-tool)`, `<Plug>(acp-next-tool)`, and `<Plug>(acp-toggle-diffs)`. Ex equivalents: `:Coterie cancel-edit` and `:Coterie rewind`. In normal mode, `[[` and `]]` jump to the previous and next sent user message via the prev/next-user hooks.
- Completion popup positioning must stay attached to the typed token when the prompt line is near the bottom/edges of the window or after transcript scrolls. The separator above the draft is a real blank transcript line, so Neovim anchors the popup against the draft without shifting the message box or hiding the separator.

## How to get to it (user POV)

1. Start `:Coterie mock`, send a first prompt to connect the session, and return to the draft (`G`).
2. Type `/` (or `/pl`) and wait for the pum; `<C-n>` completes or advances, `<CR>` accepts. The mock advertises `/plan`.
3. Inspect buffer-local mappings with `:map <buffer>` or `nvim_buf_get_keymap`; they apply only in the ACP chat buffer.
4. Type multiline drafts with `<C-j>`, submit with `:w`; use `<Plug>(acp-paste-clipboard)` or `<Plug>(acp-paste-image)` to paste text or an image in the draft. `<C-v>` is left native under the cursor.

## Driving it with coterie-verify

```bash
V=.agents/skills/verify-coterie/scripts/coterie-verify.sh
$V launch comp1
$V send comp1 ':Coterie mock' Enter
$V wait comp1 'require("acp").info().draft and require("acp").info().status == "idle"' 10
$V send comp1 'i'
$V type comp1 'wake'
$V send comp1 Escape ':w' Enter
$V wait comp1 'require("acp").info().status == "ready" and not require("acp").info().busy' 10
$V rpc comp1 'vim.inspect(vim.tbl_map(function(m) return {lhs=m.lhs, rhs=m.rhs, mode=m.mode} end, vim.api.nvim_buf_get_keymap(0, "n")))'
$V rpc comp1 'vim.inspect(vim.tbl_map(function(m) return {lhs=m.lhs, rhs=m.rhs, mode=m.mode} end, vim.api.nvim_buf_get_keymap(0, "i")))'
$V send comp1 'G'
$V send comp1 'i'
$V type comp1 '/'
sleep 0.4
$V rpc comp1 'vim.inspect(vim.fn.complete_info({"matches","selected","mode"}))'
$V pane comp1 /tmp/coterie-verify/comp1/evidence/slash-pum.txt
$V send comp1 C-n
$V send comp1 '<CR>'
```

(For `<CR>` acceptance the pum uses the insert-mode `<CR>` mapping; send literal `C-n` then `Enter`.)

Normal-mode tool fold check: send a prompt whose scenario emits at least 5 `tool_call` updates in one run (the hidden tool rows fold under a summary comment, e.g. `<!-- 5 execute -->`), put cursor on that summary line with `$V rpc comp1 'vim.api.nvim_win_set_cursor(0, {<row>, 0})'`, send `Enter` and verify the fold stays closed (native cursor movement), then send `za` and verify the fold opens.

Paste check: `$V rpc comp1 'vim.fn.setreg("+", "pasted text")'` then in insert mode `<Plug>(acp-paste-clipboard>` pastes `pasted text` into the draft; `<C-v>` in normal mode enters native visual-block mode and in insert mode acts as native literal-next. Sending `p` in insert mode inserts literal `p`.

Queued attachment check: stub `vim.g.acp_clipboard_image = function() return "image/png", <1x1 png bytes> end`, start a slow turn, queue `second`, put the cursor on the queued row and invoke `<Plug>(acp-paste-image)`. The image card renders under the queued row and the eventual `session/prompt` in `agent.log` contains the text plus image block. Repeat while inline-editing the queued text: `:w` keeps both changes; `<C-c>` discards edits, leaving the original queue item and attachments.

Queued visual-delete check: queue a text+image message during a slow turn, put the cursor on its first text row, select to the last card row with `V` (or `<C-v>`) and press `d` (or `x`): `require("acp").info().queue` drops to 0 and neither the text nor the card remains in the buffer or reaches `agent.log`. A charwise selection of part of the queued text only (not reaching the cards) still starts an inline edit; `<C-c>` cancels it and restores the queued text.

## Gotchas

- The pum only renders in the TUI; `complete_info` RPC gives the matches/selected index, and pane capture shows the popup position.
- The harness runs `--clean`, so `completeopt` is Neovim default; set it explicitly with `$V rpc comp1 'vim.opt.completeopt = "menuone,noselect"'` if testing default-complete behavior.
- Clipboard access in an isolated terminal may lack a system clipboard provider (`+` register unavailable). Use the `*` register or a custom clipboard helper if `setreg("+", ...)` errors; the plugin's own clipboard module reads via `vim.fn.has("clipboard")`/provider.
- The mock advertises `/plan`; if you need more slash entries, start a custom scenario/agent version or drive `available_commands_update` via a scenario step. The mock's session/new result includes `availableCommands`.
- `vim.api.nvim_buf_get_keymap` returns only buffer-local maps; global Neovim maps (like `<CR>`) are intentionally not listed unless the plugin overrides them buffer-locally.
