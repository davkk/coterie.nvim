# Winbar and activity

## Sub-features

- Normal winbar starts with the `⁂` coterie logo, then always-neutral `harness` (with neutral `(ro)` for read-only subagent windows above 30 columns), then `model · effort` (no cwd/branch). A local draft thread shows the harness (and any pending model/effort set with `:Coterie model`/`effort`) before its ACP connection starts. Fields are separated by ` · `. Logo/harness/model/effort are identity and never take a state colour; there is no dynamic state token after the harness.
- Activity is shown by the animated spinning dots in the buffer separator instead of a winbar dot. Child question/failure state stays in its inline tool/subagent row `[...]` indicator; the parent winbar does not add alerts.
- Session state never replaces the winbar. Buffer indicators use `AcpWinbarMode`, a copy of the colorscheme's `ModeMsg` highlight with `bold` disabled and `nocombine` set so they match Neovim's `-- INSERT --` colours without the bold `WinBar` attribute bleeding in.
- Inline editing does not replace the winbar: `[Editing]` appears in `AcpWinbarMode` on the blank separator line immediately above the message being edited, with the normal identity/counter winbar preserved. If no blank line precedes the message (for example the first message in a thread), the indicator goes on the blank line below the full message block (after its attachments) instead, so it never pushes message text. If there is no blank line below either, it is appended at end-of-line without shifting text. When editing a queued message while the agent is busy, the indicator shares the separator line after the activity dots.
- Agent questions do not replace the winbar either: `[Question]` (with ` (+N)` for queued forms) appears in `AcpWinbarMode` on the blank separator line above the active question form, and changes to `[Answering]` while editing the form. If no blank line precedes the form, it uses the same below-block/end-of-line fallback and never pushes form text.
- A pending rewind does not replace the winbar either: `[Rewinding]` appears on the blank separator line above the target user message, using the same below-block/end-of-line fallback for the first message. If no target range is available, it appears on the main transcript separator line.
- Right-aligned muted counters appear separated by ` · `: `N agent(s)` for hidden agents, `N steer`, `N queue`, and `cancelling`. At narrow widths counters compact to `Na`/`Ns`/`Nq` (`cancel`), then steer/queue drop before the agent count, then counters drop. Counter words are preferred over effort at 72 columns; compact letters are for genuinely narrow windows.
- Width-adaptive truncation degrades monotonically so content never reappears as the window shrinks: shorten model, drop effort, compact/drop counters, drop model, with `(ro)` omitted at 30 columns and below. The harness survives longest. Elastic tail appends only with leftover space in order agent name, truncated title (cap 28), then session id; title outranks session id.
- Other app states are not modes: read-only subagent is the `(ro)` trait, working/thinking/cancelling/compaction/handoff/switch are activity/status states, queued/steer are counters, preview is a floating window, and native Neovim insert/visual modes stay with Neovim's own mode display.
- Idle winbar has no activity animation; loading/thinking/working shows the animated spinning dots in the buffer separator (120 ms per frame).
- Winbar updates when model/effort change (`:Coterie model`, `:Coterie effort`) or when the config option changes from the agent (`config_option_update`).
- Thinking state shows an animated dots indicator (`.`, `..`, `...`, ` ..`, `  .` bouncing; 120 ms per frame) as virtual text on the separator blank line right below the sent prompt/above the message box (no transcript row shift). It is hidden while a compaction or handoff is in progress so those status rows have no dots.
- Prompt background highlight changes while busy without adding indicator text.
- Sending (`:w`) never moves the cursor off the line it was on. The view (`winsaveview`) is captured before submit; after the re-render the cursor is put back on the same line and column — for a draft send that row now holds the sent message text, not the empty draft at the end of the buffer. When sent from the draft the view then centers on that cursor line (`zz`); when sent from the transcript the saved view is restored unchanged, so a reader is not moved. Use the focus-draft keymap (`<Plug>(acp-focus-draft)`) to return to the empty draft. Immediate and queued sends from the draft behave the same.

## How to get to it (user POV)

1. Start `:Coterie mock` in a TUI. Look at the winbar: `⁂ harness · model · effort` on the left (no state token, no right-side cwd/branch).
2. Send a prompt and watch the animated dots in the separator while the agent works.
3. Run `:Coterie model mock-large` or `:Coterie effort high` and watch the winbar update.
4. With `[[mock:thinking]]` the agent waits before replying; the separator activity animation is visible during the pause.

## Driving it with coterie-verify

```bash
V=.agents/skills/verify-coterie/scripts/coterie-verify.sh
$V launch wb1
$V send wb1 ':Coterie mock' Enter
$V wait wb1 'require("acp").info().draft and require("acp").info().status == "idle"' 10
$V rpc wb1 'vim.wo.winbar'
$V pane wb1 /tmp/coterie-verify/wb1/evidence/idle-pane.txt
$V send wb1 ':Coterie model mock-large' Enter
$V send wb1 ':Coterie effort high' Enter
$V rpc wb1 'vim.wo.winbar'
```

Width adaptation: narrow the window (for example `vim.api.nvim_win_set_width(0, 30)`) and confirm the winbar degrades monotonically and drops tail/counters/effort before the harness, without error or overflow.

Activity while working: create `/tmp/coterie-verify/wb1/scenarios/slow.json` with `[{"sleep_ms": 2500}, {"update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "late reply"}}}]`, then:

```bash
$V send wb1 'i'
$V type wb1 '[[mock:slow]] wait'
$V send wb1 Escape
$V send wb1 ':w' Enter
sleep 0.5
$V rpc wb1 'vim.wo.winbar'
$V buf wb1 /tmp/coterie-verify/wb1/evidence/thinking-buf.json
$V pane wb1 /tmp/coterie-verify/wb1/evidence/working-pane.txt
$V wait wb1 'not require("acp").info().busy' 10
$V rpc wb1 'vim.wo.winbar'
```

The `thinking` built-in scenario is also available (`[[mock:thinking]]`) but sleeps only 400 ms; prefer a custom slow scenario for captures.

Pending prompt labels: write `steering.supported` into `/tmp/coterie-verify/wb1/scenarios/` before `:Coterie mock` and `steering.delay_ms` (for example `2000`) plus a slow scenario; while a steer request is pending, `vim.wo.winbar` contains `1 steer` (or `2 steer` for two rapid messages). Without the marker (or after a forced fallback), it contains `1 queue`.

## Gotchas

- `vim.wo.winbar` is the rendered winbar string for the current window; use `$V rpc wb1 'vim.wo.winbar'` for exact text. Pane capture shows it visually at the top of the window.
- The winbar is only visible in the TUI; a headless instance has no window/winbar to inspect.
- Model/effort labels come from the mock's config options; the mock applies `session/set_config_option` and returns updated options. Verify with `$V rpc wb1 'require("acp").info()'` (`model`, `model_label`, `effort`, `effort_label`).
- Activity frames animate on a 120 ms timer, so capture right after sending and again later.
