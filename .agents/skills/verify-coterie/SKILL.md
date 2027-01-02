---
name: verify-coterie
description: Launch and drive coterie.nvim (a Neovim ACP chat client) in a real TUI using Neovim’s built-in terminal and a deterministic mock ACP agent. Use to prove coterie.nvim changes by exercising the real buffer, keymaps, rendering, winbar, and commands and capturing evidence.
---

# Verify coterie.nvim

Use Neovim and Python 3. A headless Neovim hosts a terminal running a second, interactive Neovim. Send real keys through the terminal’s PTY and capture the screen it renders, including the winbar, folds and completion menu. Use the interactive editor’s RPC socket to inspect exact state. The bundled Python mock speaks ACP over stdio and needs no network or model.

## Launch

Run commands from the repository root. Pick a unique instance name per run (for example `t1`, `table-1`).

```bash
V=.agents/skills/verify-coterie/scripts/coterie-verify.sh
$V launch t1
```

The helper starts `nvim --clean` with this repository first on `runtimepath` and the bundled agent configured as `mock`. It waits for the interactive editor to load `:Coterie`. Set `COTERIE_REPO` to test another checkout.

Each name gets a directory under `/tmp/coterie-verify/` with its own terminal (`terminal.sock`), interactive editor (`nvim.sock`), XDG state, data and cache, `agent.log`, `scenarios/` and `evidence/`. Set `COTERIE_VERIFY_ROOT` to use another directory. Use the same environment for every command in a run.

## Doctor

Run the doctor before driving and after any failure:

```bash
$V doctor t1
```

It checks the terminal, attached UI, RPC, `:Coterie`, `require("acp")`, the mock executable and `v:errmsg`. If a check fails, run `$V cleanup t1` and relaunch. Do not drive a sick instance.

## Drive

All drives use the same helper (run from the repo root, `$V` as above).

1. Open a draft chat buffer with the mock harness. No ACP process starts until the first prompt is sent (`draft = true`, `status = "idle"`):

   ```bash
   $V send t1 ':Coterie mock' Enter
   $V wait t1 'require("acp").info().draft and require("acp").info().status == "idle"' 10
   ```

2. Type a prompt in the draft (the buffer opens in normal mode on the draft line; `i` is the buffer's insert mapping), leave insert mode, and submit with the plugin's write command `:w`. Sending starts the ACP connection and sends the prompt:

   ```bash
   $V send t1 'i'
   $V type t1 'hello from user'
   $V send t1 Escape
   $V send t1 ':w' Enter
   $V wait t1 'require("acp").info().turn_seq >= 1 and not require("acp").info().busy' 10
   ```

   `$V type` sends literal text (use `$V send t1 C-j` for a newline inside insert mode). `:w` hits the buffer's `BufWriteCmd` and submits the draft; `<Plug>(acp-send)` is optional and not mapped by default.

3. Read state as the user sees it. Pane capture shows the TUI (winbar, folds, highlights as text). Buffer JSON gives exact line content. Both use the live Neovim process, not mocks:

   ```bash
   $V pane t1 /tmp/coterie-verify/t1/evidence/reply-pane.txt
   $V buf  t1 /tmp/coterie-verify/t1/evidence/reply-buf.json
   $V rpc  t1 'require("acp").last_reply()'
   ```

   `$V rpc <name> <lua-expr>` evaluates an expression in the running Neovim (it prepends `return` if omitted). `$V wait <name> <lua-expr> [seconds]` polls an expression until it is `true`.

### ACP v2

From the repository root, run `.agents/skills/verify-coterie/scripts/verify-v2.sh` to exercise a delayed response, queued prompt, inline rewind, replay, image attachment, cancellation and a v1 chat in the same Neovim. The script creates an isolated run and prints its evidence directory.

For manual checks, create `scenarios/v2.supported` before the mock starts and set `protocol_version = 2` on its entry in `vim.g.coterie`. The mock defaults to v1.

### Mock scenarios

Switch behavior by putting `[[mock:<name>]]` in the prompt text. Built-in scenarios: `default` (echoes `Mock reply: <prompt>`), `echo`, `thinking` (timed thought chunk), `tool` (tool_call + tool_call_update), `table` (markdown table), `markdown` (heading/bold/fence), `notification` (system_notification user chunk then reply).

For anything else write a scenario JSON file into the instance's `scenarios/` dir before sending the prompt. Each step is one of:

```json
[
  {"sleep_ms": 300},
  {"update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "line one"}}},
  {"permission": {"toolCall": {"toolCallId": "c1", "kind": "edit", "title": "edit"}, "options": [{"optionId": "allow", "kind": "allow_once", "name": "Allow"}]}},
  {"respond": {"stopReason": "end_turn"}}
]
```

`update` is sent verbatim as `params.update` of a `session/update` notification for the session. `permission` sends `session/request_permission` to Neovim and waits for its reply. `sleep_ms` pauses. Steps run in a background thread, so `session/cancel` still works while sleeping. Without an explicit `respond` step the prompt gets `{"stopReason": "end_turn"}`. Example: `/tmp/coterie-verify/t1/scenarios/slow.json` then prompt `[[mock:slow]] ...`.

Elicitation steps: `{"elicitation": {"message": "...", "requestedSchema": {...}}}` sends `elicitation/create` and waits for the client reply (stored in `ctx.last_response`; optional `timeout`, `key`, `cancel_after_ms`, `omit_mode`, `omit_requested_schema`, `omit_session_id`). `elicitation_send` / `elicitation_wait` send and wait separately so multiple requests can be queued. `cancel_request` sends `$/cancel_request` for a stored request key. `echo_response` emits the last response as agent text (string prefix or `{prefix, template, path, field}`). `branch` runs nested steps using `{path, equals, then, else}` or `{path, cases, default}`. Client responses are logged in `agent.log` as both `dir: in` and `dir: elicitation_response`.

The mock advertises a model option (`mock-small`, `mock-large`) and an effort option (`low`, `medium`, `high`) so `:Coterie model`, `:Coterie effort`, and winbar config fields work. The agent log at `/tmp/coterie-verify/<name>/agent.log` records every JSON-RPC message in both directions (`dir: in` from Neovim, `dir: out` from the mock).

Steering behavior is controlled by marker files in the instance's `scenarios/` directory:

- `steering.supported` (empty file) makes `initialize` advertise `agentCapabilities._meta.steering.supported = true`. Without it the mock advertises no steering capability, so the default mock exercises queue fallback.
- `steering.delay_ms` (integer milliseconds) delays every `_session/steering` response, useful for capturing the `1 steer` winbar state.
- `steering.force_prompt_required` returns `{outcome = "promptRequired", reason = "noRunningTurn"}`; `steering.force_error` returns a JSON-RPC error. Both exercise fallback to the `N queue` state even while a mock prompt turn is active.

The mock handles `_session/steering` with `{outcome = "injected"}` when that session has an active `session/prompt` turn, otherwise `{outcome = "promptRequired", reason = "noRunningTurn"}`. Steering requests and replies appear in `agent.log` like any other protocol message.

Useful direct-drive commands:

```bash
$V send t1 ':Coterie diffs on' Enter      # toggle inline edit diffs (and render existing tool diffs)
$V send t1 ':Coterie model mock-large' Enter
$V send t1 ':Coterie new' Enter           # opens another thread in the current window
$V send t1 ':Coterie resume' Enter
$V send t1 ':Coterie reload' Enter
$V rpc  t1 'vim.inspect(vim.api.nvim_buf_get_keymap(0, "n"))'   # inspect buffer-local keymaps
$V rpc  t1 'vim.wo.winbar'                                      # inspect rendered winbar string
```

## Evidence

Write proofs to `/tmp/coterie-verify/<name>/evidence/`. A proof for a change includes:

- the action as typed (`$V send` / `$V type` sequence recorded in your notes or a shell script in the evidence dir);
- the resulting `pane` capture (what the user sees, including winbar/folds if relevant);
- the resulting `buf` JSON or RPC output (exact lines, extmarks, highlights, `acp.info()` fields, keymaps);
- relevant `agent.log` lines when the proof is about protocol messages (prompts sent, config changes, cancel).

Proof standards: drive the real user path (open `:Coterie mock`, type in the buffer, press the real keys, run the real command). Do not call internal setters to make a feature appear if the user would type keys. Capture both the action and the end state. For behavior that is time-sensitive (thinking indicator, streaming, queued prompts, folds), capture intermediate state with `sleep` plus a second capture, or use a custom scenario with `sleep_ms`.

## Cleanup

```bash
$V cleanup t1
```

Cleanup stops only the named terminal and its child editor, then removes the XDG directories and sockets. It keeps `evidence/`, `agent.log` and custom scenarios. Run cleanup even if you quit the editor using `:qa!`. Check that the mock PID from `agent.pid` is gone. Reserve `stop-all` for a dedicated root where every instance belongs to your run.

## Helpers

Run the helper from `.agents/skills/verify-coterie/scripts/`.

- `scripts/coterie-verify.sh launch <name>` — start an isolated instance.
- `scripts/coterie-verify.sh doctor <name>` — read-only health probe.
- `scripts/coterie-verify.sh send <name> <keys...>` — send keys such as `Enter`, `<CR>`, `Escape`, `Tab`, `C-j`, `C-n`, arrows and literal keys.
- `scripts/coterie-verify.sh type <name> <text>` — send literal text.
- `scripts/coterie-verify.sh rpc <name> <lua-expr>` — evaluate Lua in the instance.
- `scripts/coterie-verify.sh wait <name> <lua-expr> [seconds]` — poll until truthy.
- `scripts/coterie-verify.sh pane <name> [file]` — capture the visible terminal rows as text.
- `scripts/coterie-verify.sh resize <name> <columns> <rows>` — resize the terminal.
- `scripts/coterie-verify.sh buf <name> [file]` — dump the current buffer lines as JSON.
- `scripts/coterie-verify.sh cleanup <name>` — tear down the instance, keep evidence.
- `scripts/coterie-verify.sh stop-all` — clean up all reserved instances under the selected root.
- `scripts/mock_acp_agent.py` — deterministic ACP agent used by `vim.g.coterie.mock`.
- For live real-agent Code Mode scenarios (guide discovery and collaboration in an isolated Neovim), run `scripts/code-mode-scenarios/run.py` from the repo root. See `scripts/code-mode-scenarios/README.md` for options and evidence.

## Gotchas

- The repo has no scripted test suite right now (the old Lua tests under `tests/` were removed; new ones will be written later). Use this live harness as the verification gate.
- `:Coterie` does not map a send key by default. Sending is the buffer's `:w` (BufWriteCmd); in tests or scripts you can also feed `<Plug>(acp-send)`.
- The ACP buffer opens in normal mode in the draft area. Press `i` before typing text; after `Escape`, run `:w` to submit.
- Tool-call rows render as folded `<!-- [tool] ... [status] -->` comments; use the buffer JSON to see folded content and `$V send <name> 'za'`/cursor hover to expand.
- `:restart` persistence writes `acp-restore.json` under the instance's `XDG_STATE_HOME/nvim/`; tests of restore need a real `:restart` and then re-connecting via `--server` (the socket path stays the same).
- The terminal starts at 140 columns by 45 rows. Pane captures preserve wrapping. After resizing, wait for the new `vim.o.columns` and `vim.o.lines` before checking layout.
- The mock agent's prompt echo is intentional; `feature` tests that assert exact transcript text include the mock directive in the user row.
