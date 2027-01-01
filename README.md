Chat with a coding agent in a plain Neovim buffer.

![coterie.nvim demo](demo/assets/coterie-demo.gif)

### Inbox workflow

![coterie.nvim inbox demo](demo/assets/coterie-inbox.gif)

ACP connects an editor to a coding agent; a harness runs an agent over ACP. Coterie keeps the whole conversation in Neovim: no terminal pane, no separate chat window.

## Setup

Name your agents in `vim.g.coterie`, then open a chat with `:Coterie` and pick one:

```lua
vim.g.coterie = {
    myagent = { "my-agent", "acp" },
    another = { cmd = { "another-agent", "acp" }, protocol_version = 2 },
}
```

Coterie uses ACP v1 by default. Set `protocol_version = 2` on harnesses that support v2.

## Features

- The transcript is ordinary text: read, search, select, and quote it like code, with the draft in the same buffer.
- Send, queue, or interrupt without leaving the buffer. Edit an earlier message and `:w` to continue the conversation from there.
- Agent questions appear as text in the transcript. Answer in place; no popup pulls you out of the buffer.
- Switch agent or model mid-conversation. When you switch harnesses, the old agent writes a Markdown handoff for the new one, and past sessions can reopen under a different agent.
- The inbox (`:Coterie inbox`) stays pinned at the top at one third of the screen height. Press `<CR>` on a thread line to open it below the inbox, so both stay visible.
- Fork a thread from `:Coterie inbox` by yanking its line, pasting it, renaming the title, and writing.
- Settle a finished session with `:C settle`; it moves to the settled section of the inbox and closes.
- Workers are buffers too: launched in the background, kept out of the inbox, and opened with `gf` from their `acp://` link in the parent chat. Agents can start workers and talk to each other, no extra server needed.
- Tool activity folds away, and the agent status stays visible so you can tell whether it is working, waiting, or needs an answer.
- Paste a screenshot and it becomes an attachment on the draft or the message you are editing.
- Select text in any buffer and run `:C reply` to quote it (with path and line range for files) into the visible chat draft. Shortcut example: `vim.keymap.set("x", "<leader>r", "<Plug>(acp-reply)")`.
- Agents can coordinate workers and compare their replies through Lua tools in a separate Neovim process (Code Mode). Copy `skills/coterie/SKILL.md` into your agent's skills folder to enable that; Coterie does not install it for you.
