Chat with a coding agent in a plain Neovim buffer.

![coterie.nvim demo](demo/assets/coterie-demo.gif)

ACP is a protocol that connects an editor to a coding agent. A harness is a program that runs an agent over ACP. Coterie runs the whole conversation inside Neovim. It adds no terminal pane and no separate chat window.

## Setup

Name your agents in `vim.g.coterie`. Each entry names a harness and gives the command that starts it. Open a chat with `:Coterie` and pick an agent.

```lua
vim.g.coterie = {
    myagent = { "my-agent", "acp" },
    another = { cmd = { "another-agent", "acp" }, protocol_version = 2 },
}
```

Coterie uses ACP v1 by default. Set `protocol_version = 2` for each harness that supports v2. The setting takes effect when the agent process starts. Rewind is available on prompts the agent marks as rewindable. Edit one and use `:w` to replace that turn and everything after it.

Harness entries can set `session_list_filter = function(item) ... end` to drop entries returned by `session/list` before Coterie records them in history or offers them for resume completion. Return `false` for sessions the harness should not expose as top-level threads.

Set `subagent_tool_call_id` when a harness reports the tool call that launched a child session somewhere other than the update's top-level `toolCallId`. It can be a function that receives the update and returns the ID, or a field path such as `{ "_meta", "myagent", "toolCallId" }`. Coterie uses the ID to link the child session to its tool row.

### Agent skill

Coterie ships an installable agent skill at `skills/coterie/SKILL.md`. It is the guide to the Lua tools available through `$COTERIE_CLIENT`. Copy it into your agent's skills folder, for example `~/.claude/skills/` or `~/.agents/skills/`. Coterie does not install it automatically.

## Features

The conversation is ordinary text, and Neovim is the interface:

- You read, search, select, and quote the transcript in the same way that you handle code. The draft sits in the same buffer as the replies.
- You send a message, queue a follow-up, or interrupt the agent without a break in flow. You can also edit an earlier message. The conversation then continues from that point.
- Agent questions appear in the transcript as text. You answer in place. No popup takes you out of the buffer.
- The agent is interchangeable. You can change the agent or the model in the middle of a conversation; when you switch harnesses, the current agent writes a compaction-style Markdown handoff and the new harness receives it as context. A past session can reopen later under a different agent.
- A thread can be forked from the inbox (`:Coterie inbox`): yank its line, paste it, rename the pasted title, and `:w`. The pasted line becomes a new thread with a fresh `acp://` hash and the copied history; harnesses that advertise `sessionCapabilities.fork` fork for real, others start a seeded copy on the same harness.
- Settle the current session with `:C settle` (or `:Coterie settle`): it moves to the inbox settled section and closes. A thread waiting on a question stays active until you answer or decline it.
- Other agents are buffers too. Workers start in the background and stay out of `:Coterie inbox`. Their `acp://` links stay in the parent chat when you reopen it. Place the cursor on a link and press `gf` to open the worker’s transcript. Agents can start workers and talk to each other inside Neovim, with no extra server in between.
- Long work stays readable. Tool activity folds away until you need the detail. The buffer keeps the agent status in view, so you can tell at a glance whether the agent works, waits, or needs an answer.
- A pasted screenshot becomes an attachment in the draft, or in the queued or sent message you are editing. The image joins the conversation in the same motion that pastes text.

## Reply from another buffer

Select text in a file, terminal, diff or other buffer and run `:C reply`. The selection goes into the visible chat draft in this tab. Choose a chat when several are visible or all are hidden. File selections include their path and line range. Add your question or paste an image and send as usual with `:w`. To use one visual shortcut across buffers, map it in your config.

```lua
vim.keymap.set("x", "<leader>r", "<Plug>(acp-reply)")
```

## Code Mode

An agent can run Lua in a separate Neovim process to coordinate workers and filter their replies. Ask in chat as usual. For example, “Compare the two workers’ findings and tell me where they disagree.” Each tool is a callable table: `return vim.tbl_keys(getfenv())` lists tool names, and `return vim.inspect(getfenv())` shows each tool's description and arguments. Call `guide()` for the bundled guide.

The agent can use `list_agents()` to find a live conversation and `read_agent { name = link }` to read its last reply (including saved snapshots of archived `acp://` threads from handoffs or `@@` mentions). With `all = true` it can search the transcript locally in Lua before printing. Unsent drafts stay private. A worker can run in an existing Git worktree by passing its path as `cwd` to `launch_agent`.

```sh
nvim -l "$COTERIE_CLIENT" <<'LUA'
local results = {}
for _, name in ipairs({ "baseline", "candidate" }) do
    results[name] = read_agent { name = name }
end
return results
LUA
```

Tool calls inside a `vim.async` task suspend that task instead of blocking, so calls that wait on agents, such as several `ask_agent` calls, can run in parallel; outside a task they return directly as above.

The harness handles file edits. Coterie clears `$NVIM` and exposes agent tools over a local pipe with a per-job key. The Lua process retains the harness’s OS permissions.

## Git hooks

Enable the tracked pre-commit hook once per clone:

```sh
git config core.hooksPath .githooks
```

When a commit stages Lua files, the hook formats them with StyLua, runs `lua scripts/lint.lua`, and checks LuaLS diagnostics. Any LuaLS diagnostic blocks the commit.
