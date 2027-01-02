# Chat transcript

## Sub-features

- Start a local draft chat buffer with a configured ACP harness (`:Coterie mock`); sending the first prompt starts the ACP connection.
- Type a draft in the bottom composer and submit it (buffer `:w` / `BufWriteCmd`); the user row becomes read-only transcript.
- Stream agent text chunks into the transcript and finish the turn on `stopReason`. Streaming keeps the view following new output when the cursor is in the draft or on a queued prompt; a cursor in the transcript preserves the reader's view.
- Render tool calls as folded `<!-- [label] detail [status] -->` rows, expanding/collapsing and showing status changes. The fold summary line uses the same comment style, e.g. `<!-- 12 shell · 10 edit -->`. Medium verbosity keeps the last two completed tool rows visible; low folds every tool row (any status, including diff/image tools) under the summary, showing no tool rows beyond it; high shows all of them.
- Render compaction, handoff progress/source rows, config switches, system notifications, notices, and other system indicators as `[...]` bracket indicators. Compaction is a native fold titled with bracket text such as `[Compacting context]` or `[Context compacted]`, with status details and the summary under it; no ellipsis or animated dots, and `K` does not preview it — opening the fold is the only way to read it. Handoff is likewise a native fold titled with bracket text such as `[Handoff · <from> · <to>]`, with status details and the handoff document under it, in both the source thread and a fresh handoff thread; `K` does not preview a handoff — opening the fold is the only way to read it. Harness handoff rows replace the extra switch row, and config switches render only when model or effort actually changes. Multiline question results keep their multiline `<!-- ... -->` comment form.
- Render agent-injected system notifications as `[System notification · ...]` notes.
- Steer a prompt sent while a turn is active when the agent advertises `_meta.steering.supported`: send `_session/steering`, show it pending as `N steer`, then insert the local user row when injected. Fall back to the normal queue (`N queue`) when unsupported, errored, or `promptRequired`/`noRunningTurn`, and flush via `session/prompt` after the turn ends. In-flight steer rows reject edit/recall with a notice until they settle.

## How to get to it (user POV)

1. Open Neovim in the repo with a configured harness; run `:Coterie mock`.
2. Press `i` on the draft, type the message, press `<Esc>`, then `:w` (or `:wq`/write command) to send. The cursor stays in a fresh draft below the transcript.
3. While the agent works, type another message and `:w`. With steering advertised it shows as `N steer` and is injected into the running turn; with the default mock (no steering capability) it shows as `N queue` and is sent after the current turn ends.
4. Tool rows appear as folded comment lines; use native fold keys (`za`, `zo`, `zc`, `zR`, `zM`) to open/close them. Normal-mode `<CR>` keeps native cursor movement and does not toggle folds (see keymaps feature).

## Driving it with coterie-verify

```bash
V=.agents/skills/verify-coterie/scripts/coterie-verify.sh
$V launch chat1
$V doctor chat1
$V send chat1 ':Coterie mock' Enter
$V wait chat1 'require("acp").info().draft and require("acp").info().status == "idle"' 10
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

Steering prompt: create `/tmp/coterie-verify/<name>/scenarios/steering.supported` before `:Coterie mock`, optionally write `steering.delay_ms` (for example `1500`) to hold the pending state, and use a slow scenario so the first turn stays active. Send the first prompt, wait for `info().busy`, send `second`, capture `vim.wo.winbar` showing `1 steer` and the buffer pending row, then wait for `info().queue == 0` and capture the steered user row in the transcript. `agent.log` must contain one `_session/steering` for `second`, no second `session/prompt` for it, and one injected result. Fallback: add `steering.force_prompt_required` or `steering.force_error` instead, capture `1 queue`, and confirm the fallback text is later sent in a `session/prompt`. The default mock (no `steering.supported` marker) covers unsupported-capability queue fallback with `1 queue`.

## Gotchas

- The draft starts in normal mode in the composer below the rule; press `i` before typing. `:w` on the buffer is the submit path.
- `turn_seq` increments when a prompt starts, not when it is typed; wait for `not info().busy` too.
- Tool rows are folded by default; `$V buf` shows the folded comment line, not the output. Use `$V rpc <name> 'vim.inspect(require("acp").info())'` for status/model/turn fields.
- The mock echoes the `[[mock:...]]` directive in the user row because it is part of the prompt text.
