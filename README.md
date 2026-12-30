Chat with a coding agent in a plain Neovim buffer.

https://github.com/user-attachments/assets/c0d52d80-f4f9-4cd7-85f4-ba843080e65e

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

## Features

The conversation is ordinary text, and Neovim is the interface:

- You read, search, select, and quote the transcript in the same way that you handle code. The draft sits in the same buffer as the replies.
- You send a message, queue a follow-up, or interrupt the agent without a break in flow. You can also edit an earlier message. The conversation then continues from that point.
- Agent questions appear in the transcript as text. You answer in place. No popup takes you out of the buffer.
- The agent is interchangeable. You can change the agent or the model in the middle of a conversation; when you switch harnesses, the current agent writes a compaction-style Markdown handoff and the new harness receives it as context. A past session can reopen later under a different agent.
- Other agents are buffers too. Workers start in the background and stay out of `:Coterie inbox`. Their `acp://` links stay in the parent chat when you reopen it. Place the cursor on a link and press `gf` to open the worker’s transcript. Agents can start workers and talk to each other inside Neovim, with no extra server in between.
- Long work stays readable. Tool activity folds away until you need the detail. The buffer keeps the agent status in view, so you can tell at a glance whether the agent works, waits, or needs an answer.
- A pasted screenshot becomes an attachment in the draft. The image joins the conversation in the same motion that pastes text.

## Reply from another buffer

Select text in a file, terminal, diff or other buffer and run `:C reply`. The selection goes into the visible chat draft in this tab. Choose a chat when several are visible or all are hidden. File selections include their path and line range. Add your question or paste an image and send as usual with `:w`. To use one visual shortcut across buffers, map it in your config.

```lua
vim.keymap.set("x", "<leader>r", "<Plug>(acp-reply)")
```

## Code Mode

An agent can run Lua in a separate Neovim process to coordinate workers and filter their replies. Ask in chat as usual. For example, “Compare the two workers’ findings and tell me where they disagree.”

The agent can use `list_agents()` to find a live conversation and `read_agent { name = link }` to read its last reply (including saved snapshots of archived `acp://` threads from handoffs or `@@` mentions). With `all = true` it can search the transcript locally in Lua before printing. Unsent drafts stay private. A worker can run in an existing Git worktree by passing its path as `cwd` to `launch_agent_ui`. Run `nvim -l "$COTERIE_CLIENT" --help` for the full tool reference.

```sh
nvim -l "$COTERIE_CLIENT" <<'LUA'
local results = {}
for _, name in ipairs({ "baseline", "candidate" }) do
    results[name] = read_agent { name = name }
end
return results
LUA
```

The harness handles file edits. Coterie clears `$NVIM` and exposes agent tools over a local pipe with a per-job key. The Lua process retains the harness’s OS permissions.
