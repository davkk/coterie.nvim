# Markdown rendering

## Sub-features

- Render agent markdown text (headings, emphasis, fenced code blocks) in the transcript with markdown syntax highlighting.
- Convert markdown tables into box-drawn aligned tables that fit the window width, without truncating cell content unnecessarily.
- Show inline edit diffs when `:Coterie diffs on` is active, as fenced `diff` blocks under edit tool calls.
- Keep attachment cards out of a trailing blockquote paragraph: when a message, queued prompt, draft, or agent text ends in a blockquote, a blank line separates the text from the card so markdown highlighting does not paint the card border as quote text. Plain (non-quote) messages keep the card directly under the text.

## How to get to it (user POV)

1. Start `:Coterie mock` in a Neovim TUI.
2. Send a prompt; the agent's reply contains markdown (headings, bold, fenced code, tables). The transcript shows the rendered text in place.
3. Run `:Coterie diffs on` or `:Coterie diffs off` to toggle inline diffs for tool calls in the current transcript.

## Driving it with coterie-verify

```bash
V=.agents/skills/verify-coterie/scripts/coterie-verify.sh
$V launch md1
$V send md1 ':Coterie mock' Enter
$V wait md1 'require("acp").info().draft and require("acp").info().status == "idle"' 10
$V send md1 'i'
$V type md1 '[[mock:markdown]] heading and code'
$V send md1 Escape
$V send md1 ':w' Enter
$V wait md1 'require("acp").info().turn_seq == 1 and not require("acp").info().busy' 10
$V buf md1 /tmp/coterie-verify/md1/evidence/markdown-buf.json
$V pane md1 /tmp/coterie-verify/md1/evidence/markdown-pane.txt
```

Table scenario:

```bash
$V send md1 'i'
$V type md1 '[[mock:table]] cells'
$V send md1 Escape
$V send md1 ':w' Enter
$V wait md1 'require("acp").info().turn_seq == 2 and not require("acp").info().busy' 10
$V buf md1
```

Expected table lines (from `lua/acp/render.lua`: box chars `┌┬┐├┼┤└┴┘`, header row `│ Name  │ Description │`, `alpha`/`beta` rows). For custom markdown or table content, write a scenario JSON in `/tmp/coterie-verify/md1/scenarios/custom.json` with an `agent_message_chunk` update and prompt `[[mock:custom]]`.

Highlight check (for treesitter/markdown highlighting regressions): inspect extmark highlights on the buffer with

```bash
$V rpc md1 'vim.inspect(vim.tbl_count(vim.api.nvim_buf_get_extmarks(0, -1, 0, -1, {details=true})))'
```

and compare marks on transcript markdown lines before/after tool call bursts.

## Gotchas

- Use `$V resize md1 80 32` and `$V wait md1 'vim.o.columns == 80 and vim.o.lines == 32'` to test truncation on a narrower screen.
- The harness runs `nvim --clean`, so only Neovim's bundled parsers are installed; markdown highlighting comes from the plugin's own regex/highlighter and bundled treesitter, not a user config.
- `:Coterie diffs on` only adds diff blocks for tool calls whose content includes a diff (`type = "diff"`); use a custom scenario with a `tool_call`/`tool_call_update` containing `{"type":"diff","path":"...","oldText":"...","newText":"..."}` to drive it.
