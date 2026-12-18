# Winbar and activity

## Sub-features

- Winbar shows activity first on the left, then `harness · model · effort · context` when `usage_update` supplies a positive context size (no cwd/branch).
- When editing a past or queued message inline, yellow caps `EDIT` (`AcpWinbarEdit`) appears right-aligned at the far right of the winbar instead of the old left-side `editing` note. Editing an inline question keeps the left-side `question` note and does not show `EDIT`.
- Context fill renders `used/size` compactly right of effort, e.g. `12.3k/200k` or `1k/1M` (`AcpWinbarContext`); omitted when usage is missing or `size <= 0`.
- Width-adaptive truncation keeps the winbar inside the window: narrow windows shorten the model and drop context before effort, then drop other fields, reserving space for `EDIT` while editing.
- Idle winbar starts blank on the left; loading/thinking/working shows the busy frame; pending prompts show `N steer` while steering or `N queue` while queued.
- Winbar updates when model/effort change (`:Acp model`, `:Acp effort`) or when the config option changes from the agent (`config_option_update`).
- Thinking state shows an animated dots indicator (`.`, `...`, ` ..`, `  .`) in the separator virtual line right below the sent prompt/above the message box (no transcript row shift).
- Prompt background highlight changes while busy without adding indicator text.

## How to get to it (user POV)

1. Start `:Acp mock` in a TUI. Look at the winbar: `harness · model · effort` on the left (no right-side cwd/branch); context appears after effort once the agent sends `usage_update`.
2. Send a prompt and watch the left busy indicator while the agent works.
3. Run `:Acp model mock-large` or `:Acp effort high` and watch the winbar update.
4. With `[[mock:thinking]]` the agent waits before replying; the winbar busy state is visible during the pause.

## Driving it with coterie-verify

```bash
V=.agents/skills/verify-coterie/scripts/coterie-verify.sh
$V launch wb1
$V send wb1 ':Acp mock' Enter
$V wait wb1 'require("acp").info().status == "ready"' 10
$V rpc wb1 'vim.wo.winbar'
$V pane wb1 /tmp/coterie-verify/wb1/evidence/idle-pane.txt
$V send wb1 ':Acp model mock-large' Enter
$V send wb1 ':Acp effort high' Enter
$V rpc wb1 'vim.wo.winbar'
```

Context fill: create `/tmp/coterie-verify/wb1/scenarios/usage.json` with `[{"update": {"sessionUpdate": "usage_update", "used": 12345, "size": 200000, "cost": {"amount": 0.01, "currency": "USD"}}}, {"update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "usage reply"}}}]`, send `[[mock:usage]] prompt`, then check:

```bash
$V rpc wb1 'vim.wo.winbar'
$V pane wb1 /tmp/coterie-verify/wb1/evidence/context-pane.txt
```

The winbar ends with `· 12.3k/200k` and the `AcpWinbarContext` group matches the other config fields. Without any `usage_update`, `vim.wo.winbar` has no context segment. Narrow the window (for example `vim.api.nvim_win_set_width(0, 30)`) and confirm the winbar drops context/effort/harness without error or overflow.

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

Pending prompt labels: write `steering.supported` into `/tmp/coterie-verify/wb1/scenarios/` before `:Acp mock` and `steering.delay_ms` (for example `2000`) plus a slow scenario; while a steer request is pending, `vim.wo.winbar` contains `1 steer` (or `2 steer` for two rapid messages). Without the marker (or after a forced fallback), it contains `1 queue`.

## Gotchas

- `vim.wo.winbar` is the rendered winbar string for the current window; use `$V rpc wb1 'vim.wo.winbar'` for exact text. Pane capture shows it visually at the top of the window.
- The winbar is only visible in the TUI; a headless instance has no window/winbar to inspect.
- Model/effort labels come from the mock's config options; the mock applies `session/set_config_option` and returns updated options. Verify with `$V rpc wb1 'require("acp").info()'` (`model`, `model_label`, `effort`, `effort_label`).
- Context fill comes from `state.usage` set by `usage_update`; the mock scenario step must be a real `usage_update` session update. Check `vim.inspect(require("acp").info().usage)` and `vim.wo.winbar`.
- Activity frames animate on a 200 ms timer, so capture right after sending and again later.
