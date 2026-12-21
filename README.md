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
- While the agent is working, `:w` queues your draft. Use `:w!` to queue a nonempty draft and interrupt the current turn. When the turn ends, Coterie sends all queued messages together in one new turn. When idle, both commands send immediately.
- Press `Ctrl-C` to interrupt the current turn without submitting your draft. Any queued messages still go out when the turn ends. During an inline edit or a question, `Ctrl-C` cancels that edit or question first.
- The winbar shows `N queue` for queued messages, `N steer` for pending messages from other agents that can join the active turn, purple `QUESTION` for pending questions, and yellow `EDIT` while editing a message.
- Answer forms inline. With the cursor inside `[ ]`, press `rx` to mark a choice. Type after `Answer:` or the optional `Note:` under a choice list, then use `:w` to submit the form. Each session shows one form at a time. `QUESTION +2` means two more forms are waiting. Submitting, declining (`:Acp question decline`), or cancelling (`:Acp question cancel`) opens the next form in arrival order.
- Toggle inline edit diffs with `:Acp diff` or set them with `:Acp diff on` or `:Acp diff off` (default). `:Acp diffs` is an alias. Diffs stay visible at any verbosity when enabled.
- Changing verbosity or diffs updates the current ACP buffer and saves the setting for new buffers across Neovim restarts. Other open buffers keep their settings. Outside an ACP buffer, these commands change only the saved defaults.
- Each compaction has its own transcript comment, initially `<!-- Compacting context... -->` and then `<!-- Context compacted -->` on success. Use `zo` on the comment to see its ID, status and any summary or error the agent supplied. Compaction folds start closed at every verbosity.
- Press `K` on a system notification, session message, tool call, or compaction indicator to see its full details. Press `K` again to focus the preview and `q` to close it.
- Agents can launch and message named workers directly over [Neovim RPC](#agent-rpc).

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

## Agent RPC

Coterie gives each harness the parent Neovim socket in `$NVIM` and its own caller token in `$COTERIE_SESSION_TOKEN`. The token identifies the sender for replies and the `(you)` marker in agent listings. Anyone with socket access can run Lua in that Neovim instance.

Run this from a harness shell to list live agents. Change `tool` and `args` to make another request.

```bash
nvim -l - <<'LUA'
local tool, args = "list_agents", {}
local ch = vim.fn.sockconnect("pipe", assert(vim.env.NVIM), { rpc = true })
local result = vim.rpcrequest(ch, "nvim_exec_lua", 'return require("acp_rpc").call_tool(...)',
    { tool, args, assert(vim.env.COTERIE_SESSION_TOKEN) })
local id = result.id
while result.status == "pending" do
    vim.wait(200)
    result = vim.rpcrequest(ch, "nvim_exec_lua", 'return require("acp_rpc").poll(...)', { id })
end
vim.fn.chanclose(ch)
if result.isError then error(result.text, 0) end
io.stdout:write(result.text, "\n")
LUA
```

| Tool | Example Lua arguments |
| --- | --- |
| `list_agents` | `{}` |
| `list_harnesses` | `{}` |
| `launch_agent_ui` | `{ name = "reviewer", harness = "codex", prompt = "Review the diff" }` |
| `set_agent_model` | `{ name = "reviewer", model = "small" }` |
| `send_agent` | `{ name = "reviewer", message = "Focus on the queue" }` |
| `ask_agent` | `{ name = "reviewer", message = "What did you find?", timeout_seconds = 120 }` |
| `wait_agent` | `{ names = { "reviewer", "writer" }, any = true, timeout_seconds = 120 }` |
| `read_agent` | `{ name = "reviewer", all = true }` |
| `stop_agent` | `{ name = "reviewer" }` |

Choose a configured harness from `list_harnesses`. Launch accepts optional `cwd`, `model`, `effort` and `prompt` fields. You can request a model change mid-turn. The harness decides when it takes effect.

Address an existing session by name, session ID or token. `send_agent` returns immediately after sending, steering or queuing the message. `ask_agent` waits for the reply. `wait_agent` waits for all other named workers by default. Set `any = true` to return when one is idle. Both waits default to 600 seconds. `read_agent` returns the latest reply unless you request the full transcript with `all = true`.

`call_tool` returns a completed result with `text` and `isError`, or a pending request ID. Polling consumes the completed result. Unread results expire five minutes after completion.

## Linting and type checking

Install Luacheck (`brew install luacheck` or `luarocks install luacheck`) and run `luacheck lua plugin` from the repository root.

Lua Language Server (`brew install lua-language-server`) reads the type hints in the Lua source. Run `lua-language-server --check=.` from the repository root with `VIMRUNTIME` set to Neovim's runtime directory. Inside Neovim, `:!lua-language-server --check=.` inherits it automatically.
