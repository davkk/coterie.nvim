## something to explore and think about:

- [x] figure out other way to spawn /nvim-agent than via mcp. as my team org disallows 3rd party mcps in cursor so it cannot load the one we are supplying as part of acp connection. We discussed doing the RPC approach like nvimctl previously did, avoiding MCP entirely
- [x] support question asking from agent
- [x] message queue uses ACP steering by default for messages sent while a turn is active when the agent advertises `agentCapabilities._meta.steering.supported` (`_session/steering`), with queue fallback when unsupported, errored, or `promptRequired`/`noRunningTurn`; winbar shows `N steer` / `N queue`.

---

## regular todos that should be simple

- [x] display if agent decided to spawn builtin subagent instead
- [x] show full command, do not escape/remove double dash in flags in shell tool call lines
- [x] K hover closing when new toolcall comes in and folds
- [x] rewrite queued inline instead of populating message box
- [x] table renderer truncates cell content (may split inline markdown like backticks and break treesitter highlighting afterwards)
- [x] close connection on :restart (verify if done fully)
- [x] hide thinking indicator completely. sending prompt should not move the screen until the response/tool calls arrive. it should only color the bg of prompt as it does now
- [x] view subagents working somehow if the agent decides to spawn builtin
- [x] c-v should work natively, not paste into message box. `p`/`P` is for pasting only. or ctrl-shift-v but i guess that is ghostty handling it
- [x] intercept p/P when clipboard contains an image to attach it instead of pasting binary
- [x] sometimes highlighting markdown breaks when lots of tool calls (i think) is happening or backticks in the output. treesitter highlighter goes crazy and loses its footing. likely caused by table rendering truncating cell content and splitting inline markdown (e.g. unclosed backticks) so highlighting stays broken afterwards
- [x] fix skill autocomplete pum position. sometimes it is off the window, or offset by lines, etc.
- [x] highlighting of the skill after slash or at or dollar sign with syntax if possible
- [x] get rid of enter to open folds; any non-standard native keymap should not exist in acp buffer — any keymap that shadows a native mapping with non-intuitive action should be removed or replaced; want native Neovim feel in acp buffer
- [x] revamp `turn ended: cancelled` indicator. it should differ from tool call some how, idk how yet
- [x] i should be able to view the whole untruncated command/tool call in hover popup window
- [x] image hover popup crops the image when hovering an image (show full image fit in hover window)
- [x] revamp buffer naming: use unique session ids instead of harness+project+name/seq (harness-agnostic, ready for server switch)
- [x] queued/inline message editing should support intuitive native editing everywhere like dw; avoid hand-simulated keymaps; delegate editing to Neovim where possible
- [x] allow sending/queueing a follow-up immediately after sending a prompt: keep sent prompt highlighted and show an editable message box below with cursor moved to it
- [x] allow :Acp <harness> <session> to open/resume that session with fuzzy session autocomplete

---

## ideas for future

- [ ] bring back threads sidebar (we dropped it for now; revisit once core ACP client features are done)
- [ ] it is not clear that the next save will rewind and resend past message that you hit `i` on
- [ ] make it obvious near the cursor when editing a past message: the inline `[Editing message ...]` cue was removed because it conflicted with the inline question UI; figure out a better approach later
- [ ] after compaction: do not show compaction result, just indicator and allow for hover to view full content
- [ ] annotation/reply to content tool in the ui after selecting any content in output area
- [ ] I should be able to switch acp server mid convo along with model etc. with the same separator indicator of switch (+ context handoff?)
- [ ] autocomplete for files? fuzzy find. idk if needed over c-x c-f builtin
- [ ] render Mermaid diagrams: `mmdc` renders PNG/SVG via headless Chromium/Puppeteer (`@mermaid-js/mermaid-cli` + Chromium); image display needs Kitty graphics/tmux passthrough, while `mermaid-ascii` gives a portable plain-text option
