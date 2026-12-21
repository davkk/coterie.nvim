# coterie.nvim

Chat with coding agents in a plain Neovim buffer.

A Neovim client for [Agent Client Protocol](https://agentclientprotocol.com) (ACP) agents, built to feel native: no terminal pane or separate TUI, just buffers, windows, and commands.

- Chat lives in a normal buffer over any ACP harness (opencode, Claude Code, Codex, Cursor).
- The solid square and harness name in the winbar share a status color. Green means idle, yellow means busy or loading, and red flags a question or failure. Dots above the prompt keep moving as the agent goes from thinking to working.
- Persistent sessions: history, harness-agnostic `:Acp resume`, `:Acp <harness> <session>` with fuzzy session completion, and automatic buffer restore after Neovim `:restart`.
- Run `:Acp id` in a chat to print `:Acp resume <full-session-id>`. The winbar shows the first 12 characters when space permits. You can resume with that prefix if it uniquely identifies a saved session. Read-only subagents show their ID only.
- Between turns, use `:Acp harness [name]` to switch the current buffer to a fresh session in the same directory. With no name, it opens the harness picker. Set the destination model or effort before sending to show all three settings in one switch indicator.
- Earlier turns stay visible and can be quoted with `:Acp reply`. The new harness receives the text and attachments you submit. Rewind and inline editing of sent prompts apply to the active session. After a switch, Coterie saves transcript snapshots beside its session history, including a copy of the active session for harnesses that resume without replaying messages.
- Use normal Neovim commands such as `i`, `o`, or `dw` to edit queued messages and sent prompts with an ACP rewind point. The first change activates `EDIT`. Restoring the original text or running `:Acp cancel-edit` cancels the edit.
- Use `:w` to update a queued message. **Saving an edited sent prompt replaces that turn and discards later conversation history.** `:Acp rewind` removes the selected turn and later turns without resending. Codex keeps file changes and provides rewind points for eligible turn starts after the first prompt.
- Use `:Acp verbosity` to see the current ACP buffer's setting or the saved default outside an ACP buffer. `:Acp verbosity low` shows one summary per group of calls. `medium` (the initial default) keeps the last four calls visible, with skills and subagents shown separately. `high` shows every call without folds. Use `zo`, `zc`, and `za` to open, close, and toggle folds in each window.
- Select transcript text with `v`, `V`, or `Ctrl-V` and type `:Acp reply`. Neovim adds the `'<,'>` range automatically. Coterie appends a Markdown quote to your draft and opens Insert mode below it. Use `:w` to send.
- Messages sent during an active turn use ACP steering (`_session/steering`) when the agent advertises `_meta.steering.supported` on the initialize result or under `agentCapabilities`. If steering is unavailable or fails, Coterie queues the message for the next turn. Right-aligned winbar indicators show `N steer` / `N queue`, purple `QUESTION` for pending questions, and yellow `EDIT` while editing a message.
- Answer forms inline. With the cursor inside `[ ]`, press `rx` to mark a choice. Type after `Answer:` or the optional `Note:` under a choice list, then use `:w` to submit the form. Each session shows one form at a time. `QUESTION +2` means two more forms are waiting. Submitting, declining (`:Acp question decline`), or cancelling (`:Acp question cancel`) opens the next form in arrival order.
- Toggle inline edit diffs with `:Acp diff` or set them with `:Acp diff on` or `:Acp diff off` (default). `:Acp diffs` is an alias. Diffs stay visible at any verbosity when enabled.
- Changing verbosity or diffs updates the current ACP buffer and saves the setting for new buffers across Neovim restarts. Other open buffers keep their settings. Outside an ACP buffer, these commands change only the saved defaults.
- Each compaction has its own transcript comment, initially `<!-- Compacting context... -->` and then `<!-- Context compacted -->` on success. Use `zo` on the comment to see its ID, status and any summary or error the agent supplied. Compaction folds start closed at every verbosity.
- Press `K` on a system notification, session message, tool call, or compaction indicator to see its full details. Press `K` again to focus the preview and `q` to close it.
- Built-in `nvim_agent` MCP server plus an RPC CLI fallback lets agents inspect and drive Neovim and delegate work to named subagents.

## Working with agents

Coterie opens up to three ACP windows per tab, including the main chat. Additional named workers and workers launched from a hidden buffer keep running in hidden buffers. Manual splits are unrestricted.

Each built-in subagent has one status line in the parent chat. It shows the assignment or result when available. Press `K` for the details supplied by the harness. Some harnesses provide only a name and status.

Place the cursor on the full `acp://` name in a status line, session message or linked tool call. Use native `gf` to open it in the current window or `Ctrl-W f` for a split. The name can wrap across screen rows. Coterie creates a read-only subagent buffer on demand and wipes it when its last window closes. You can reopen the transcript from the parent while the session is connected.

Use `:Acp agent <Tab>` to complete an agent name, buffer number or subagent token. The menu shows the harness and current activity. `:Acp agent reviewer` focuses a visible reviewer or reuses a worker window for a hidden one. The previous worker keeps running. The parent winbar shows the agent count or a notice such as `reviewer asks` or `reviewer failed`.

`:Acp agents` lists agents and their states. Active subagents without an open buffer show a token in place of the buffer number. Completed subagents disappear from this list when their last window closes. For open buffers, use `:b 12` or `:sbuffer 12` to switch or split manually.

## Harness configuration
Set `vim.g.coterie` to a map of harness names to command strings, argument lists, or tables with `cmd` and optional `client_meta` fields.

```lua
vim.g.coterie = {
    plain = { "plain-agent", "acp" },
    extended = {
        cmd = { "extended-agent", "acp" },
        client_meta = { exampleExtension = true },
    },
}
```

`client_meta` is sent as `initialize.params.clientCapabilities._meta` on a new connection. A command launched without a harness name uses that metadata only if its arguments exactly match a single configured harness.

## Clipboard images

In the draft, use `"+p` or `"+P` to attach an image from the system clipboard. With `clipboard=unnamedplus`, plain `p` and `P` work too. Puts from other registers, such as `"ap`, always use Neovim's normal behavior. You can also map `<Plug>(acp-paste-image)` explicitly.

Neovim's clipboard provider only exposes text through registers; there is no universal API for typed/image clipboard contents. coterie uses the system pasteboard on macOS and Windows, and detects `wl-paste`/`xclip` on Linux/Wayland/X11 (honoring a configured `vim.g.clipboard` paste command when it is one of those tools). If you use another clipboard manager, provide a reader via `vim.g.acp_clipboard_image`:

```lua
-- Command whose stdout is raw image bytes (PNG/JPEG/WebP/GIF magic is detected)
vim.g.acp_clipboard_image = { "copyq", "clipboard", "--mime", "image/png" }

-- Or a function returning (mime, raw_bytes) or raw image bytes
vim.g.acp_clipboard_image = function()
    return "image/png", vim.fn.readblob "/tmp/screenshot.png"
end

-- Disable built-in detection entirely
vim.g.acp_clipboard_image = false
```

## Agent RPC CLI (no MCP required)

When MCP is available, coterie still injects the `nvim_agent` MCP server as before. If a harness or organization blocks third-party MCP servers (for example Cursor orgs), agents can use the same `nvim_agent` operations over the local Neovim RPC socket with `bin/nvim-agent-rpc`. The CLI calls `require("acp_mcp").handle_acp_message("tools/call", ...)`, so it goes through the same `acp.mcp_tool` registry controllers rather than duplicating tool logic.

Coterie sets these variables explicitly on each spawned ACP harness job (`jobstart(..., { env = ... })`):

| Variable | Meaning |
| --- | --- |
| `COTERIE_RPC_CLI` | Absolute path to this repo's `bin/nvim-agent-rpc` launcher |
| `COTERIE_RPC_SOCKET` | Neovim listen address (Unix socket; also set as `NVIM`) |
| `COTERIE_SESSION_TOKEN` | Calling session's ACP token (identifies the caller and attaches `[from ...]`) |
| `COTERIE_SESSION_ADDRESS` | Calling session's name if named, otherwise its token |

The CLI reads those environment variables by default, so inside a coterie session no flags are needed:

```bash
"$COTERIE_RPC_CLI" harnesses
"$COTERIE_RPC_CLI" launch reviewer --harness mock --model mock-large --effort high --prompt "Review the diff"
"$COTERIE_RPC_CLI" set-model reviewer mock-small
"$COTERIE_RPC_CLI" ask reviewer "What did you find?"
"$COTERIE_RPC_CLI" send reviewer "Now check the tests"
"$COTERIE_RPC_CLI" wait reviewer --timeout 120
"$COTERIE_RPC_CLI" read reviewer --all
"$COTERIE_RPC_CLI" list
"$COTERIE_RPC_CLI" stop reviewer
```

The CLI output is the same text returned by the MCP tools. It exits non-zero when a tool reports `isError`. Use `--json` for `{ "isError": bool, "text": string }`, `--stdin` / `--message-file` / `--prompt-file` for multi-line text, and `--socket` / `--token` to override the environment. Run `"$COTERIE_RPC_CLI" --help` for the full list.

`send` and `ask` use the same steering and queue behavior as the chat buffer. `send` returns immediately and reports whether the message was sent, is being steered, or was queued. `ask` waits for the turn that receives the message to finish. `launch` reports whether the worker started in a split or a hidden buffer, and `wait` waits for workers to become idle.

`set-model NAME MODEL` and the MCP tool `set_agent_model` (with `name` and `model`) match a model name or ID against the target's advertised ACP choices. Both send the request immediately, including during an active turn, and keep the existing session. The harness decides when to switch. A confirmed setting can still apply only to the next turn.

The CLI waits up to 15 seconds for the harness. It reports whether the harness confirmed the model or accepted the request without confirmation. Unsupported, rejected, and timed-out requests return errors. The synchronous MCP stdio bridge can report only local validation errors or an unconfirmed request.

From a shell outside the spawned job, pass `COTERIE_RPC_SOCKET` and `COTERIE_SESSION_TOKEN` (or `--socket` and `--token`):

```bash
COTERIE_RPC_SOCKET=/tmp/coterie-verify/demo/nvim.sock \
COTERIE_SESSION_TOKEN=6cbfff7aba70 \
bin/nvim-agent-rpc list
```

Discovery: an agent can find the launcher through `COTERIE_RPC_CLI` in its environment and list the commands with `"$COTERIE_RPC_CLI" --help`; coterie does not inject extra delegation prompt text for the RPC path. The suggested `nvim-agent` skill update is:

```markdown
If the `nvim_agent` MCP tools are not in your tool list and `COTERIE_RPC_CLI` is set, use that CLI over Neovim RPC:

- `"$COTERIE_RPC_CLI" harnesses`
- `"$COTERIE_RPC_CLI" launch NAME --harness H [--model M] [--effort E] [--cwd D] [--prompt TEXT]`
- `"$COTERIE_RPC_CLI" set-model NAME MODEL`
- `"$COTERIE_RPC_CLI" send NAME MESSAGE`
- `"$COTERIE_RPC_CLI" ask NAME MESSAGE [--timeout SECONDS]`
- `"$COTERIE_RPC_CLI" wait [NAME...] [--any] [--timeout SECONDS]`
- `"$COTERIE_RPC_CLI" read NAME [--all]`
- `"$COTERIE_RPC_CLI" list`
- `"$COTERIE_RPC_CLI" stop NAME`

The CLI reads `COTERIE_RPC_SOCKET` and `COTERIE_SESSION_TOKEN` from the environment automatically, so the calling session identity is attached. Run `"$COTERIE_RPC_CLI" --help` for options.
```

Security and lifecycle: the server uses only Neovim's local listen address (a per-user Unix socket, started on demand if `v:servername` is empty; no TCP listener is added). Each spawned job gets only its own session token; the token only resolves the caller's existing ACP session for identity and does not grant broader control than local RPC access already provides. The CLI closes its channel after each request. Pending tool results are held in memory with a 5-minute TTL cleanup after completion, and existing `VimLeavePre`/session cleanup still stops agents and the MCP HTTP listener.
