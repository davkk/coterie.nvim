# Chat transcript

## Sub-features

- Start a chat buffer with a configured ACP harness (`:Acp mock`).
- Type a draft in the bottom composer and submit it (buffer `:w` / `BufWriteCmd`); the user row becomes read-only transcript.
- Stream agent text chunks into the transcript and finish the turn on `stopReason`.
- Render tool calls as folded `<!-- [label] detail [status] -->` rows, expanding/collapsing and showing status changes.
- Render agent-injected system notifications as `<!-- System notification · ... -->` notes.
- Queue a prompt sent while a turn is in flight and flush it when the turn ends.

## How to get to it (user POV)

1. Open Neovim in the repo with a configured harness; run `:Acp mock`.
2. Press `i` on the draft, type the message, press `<Esc>`, then `:w` (or `:wq`/write command) to send. The cursor stays in a fresh draft below the transcript.
3. While the agent works, type another message and `:w`; it appears queued and is sent after the current turn ends.
4. Tool rows appear as folded comment lines; use native fold keys (`za`, `zo`, `zc`, `zR`, `zM`) to open/close them. Normal-mode `<CR>` keeps native cursor movement and does not toggle folds (see keymaps feature).

## Driving it with coterie-verify

```bash
V=.agents/skills/verify-coterie/scripts/coterie-verify.sh
$V launch chat1
$V doctor chat1
$V send chat1 ':Acp mock' Enter
$V wait chat1 'require("acp").info().status == "ready"' 10
$V send chat1 'i'
$V type chat1 'hello from user'
$V send chat1 Escape
$V send chat1 ':w' Enter
$V wait chat1 'require("acp").info().turn_seq == 1 and not require("acp").info().busy' 10
$V buf chat1 /tmp/coterie-verify/chat1/evidence/reply-buf.json
$V pane chat1 /tmp/coterie-verify/chat1/evidence/reply-pane.txt
```

Tool call round trip:

```bash
$V send chat1 'i'
$V type chat1 '[[mock:tool]] run a tool'
$V send chat1 Escape
$V send chat1 ':w' Enter
$V wait chat1 'require("acp").info().turn_seq == 2 and not require("acp").info().busy' 10
$V buf chat1 /tmp/coterie-verify/chat1/evidence/tool-buf.json
```

System notification round trip: send a prompt containing `[[mock:notification]]`, then confirm the buffer contains `<!-- System notification · System notification · kind: shell · status: success · title: Test task -->` (or the exact rendered line from `$V buf`). Queued prompt: create `/tmp/coterie-verify/chat1/scenarios/slow.json` with a `sleep_ms: 1500` then an `agent_message_chunk`, send `[[mock:slow]] first`, immediately send `second`, capture the buffer showing the queued row, then wait for both replies.

## Gotchas

- The draft starts in normal mode in the composer below the rule; press `i` before typing. `:w` on the buffer is the submit path.
- `turn_seq` increments when a prompt starts, not when it is typed; wait for `not info().busy` too.
- Tool rows are folded by default; `$V buf` shows the folded comment line, not the output. Use `$V rpc <name> 'vim.inspect(require("acp").info())'` for status/model/turn fields.
- The mock echoes the `[[mock:...]]` directive in the user row because it is part of the prompt text.
