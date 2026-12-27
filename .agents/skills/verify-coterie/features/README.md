# coterie.nvim feature map

Live-verification map for the user-facing features of coterie.nvim. Each file answers: what it is, how a user reaches it, how this harness drives it, and what observable end state proves it works. Harness details and helper commands live in `../SKILL.md`.

- [chat-transcript.md](chat-transcript.md) — start a session, send prompts, stream replies/tool calls/notifications, queue messages.
- [markdown-rendering.md](markdown-rendering.md) — agent markdown, tables, code fences, and inline edit diffs.
- [winbar-and-activity.md](winbar-and-activity.md) — winbar segments, busy/thinking indicator, model and effort config.
- [completions-and-keymaps.md](completions-and-keymaps.md) — slash autocomplete popup, draft editing, and buffer-local keymaps.
- [sessions-and-restore.md](sessions-and-restore.md) — `:Coterie new/model/effort/diffs/reload`, `:Coterie <harness> <session>` fuzzy resume, session history/resume, and `:restart` restore.
