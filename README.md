# coterie.nvim

Chat with coding agents in a plain Neovim buffer.

A Neovim client for [Agent Client Protocol](https://agentclientprotocol.com) (ACP) agents, built to feel native: no terminal pane or separate TUI, just buffers, windows, and commands.

- Chat lives in a normal buffer over any ACP harness (opencode, Claude Code, Codex, Cursor).
- Persistent sessions: history, harness-agnostic `:Acp resume`, and automatic buffer restore after Neovim `:restart`.
- Toggle inline edit diffs below tool calls with `:Acp diffs` (or `:Acp diffs on|off`).
- Built-in `nvim_agent` MCP server lets agents inspect and drive Neovim and delegate work to named subagents.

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
