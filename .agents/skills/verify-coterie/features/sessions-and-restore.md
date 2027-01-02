# Sessions and restore

## Sub-features

- `:Coterie new [harness|cmd]` opens a new local draft thread in the current window; previous sessions stay alive in hidden buffers. Draft threads show `draft = true`, `status = "idle"`, buffer name `coterie://new/<token>`, and start no ACP process until the first prompt is sent.
- `:Coterie <harness> <session>` resumes a recorded session using that explicit harness (overriding any different or missing harness in history); the second argument has fuzzy session completion over id/title/cwd filtered to that harness.
- `:Coterie model [model] [effort]`, `:Coterie effort [level]`, `:Coterie diffs [on|off]`, `:Coterie reload` operate on the current session.
- Session history records sessionId, harness, cwd, model/effort, buffer name, title; `:Coterie resume` lists/restores history sessions (agent supports `session/list`).
- `:restart` saves active root sessions (cmd/cwd/harness/name/session_id/model/effort/window tab+geometry) to `stdpath(state)/acp-restore.json`; after restart, windows/buffers restore and root ACP sessions auto-resume, skipping read-only child sessions.
- Connections/agents stop on Neovim exit (`VimLeavePre` shutdown) and `BufDelete`/`BufWipeout` cleanup; hidden buffers survive window close.
- Inbox layout: `:Coterie inbox` opens `coterie://inbox` in the current window (`:edit`; no split; the plugin only sets `winfixheight` and never manipulates the height itself). `<CR>` on a thread line focuses its window if visible, else opens it in the current window.
- Inbox fork: yank a thread line in `coterie://inbox`, paste it, rename the pasted title, and `:w`. The duplicate line becomes a new background thread with a fresh `acp://` hash and the pasted title; an unedited paste forks as `<title> (copy)`. The fork uses `session/fork` when the harness advertises `sessionCapabilities.fork`, otherwise a new same-harness session seeded with the transcript (the transcript reaches the agent as context on the fork's first prompt). The source thread must be finished (not working or waiting on a question). Worker lines cannot be forked; fork the parent.
- Inbox child settling: deleting a child/subagent line and `:w`, or running `:Coterie settle` on it, settles that child and its descendants, closes live sessions and hides it under its active parent. Settling the parent still settles the whole tree; settled children show again when the settled parent fold is open. Deleting a settled child line under a settled parent forgets it.
- Inbox active agents: under an active parent, child rows mirror the parent's agent summary: live non-failed workers plus working or questioning read-only subagents. Inactive historical child records and failed child agents stay out of the active tree, while manually nested threads remain visible. Settling the parent still shows its full tree under the settled fold.
- Inbox folds: collapsing a session line with children survives inbox refreshes and line shifts; the closed state is keyed by thread URI, and the `# settled` section keeps its own open/closed state.
- The mock advertises `sessionCapabilities.fork` only when a `fork.supported` file exists in its scenario dir (created before the mock starts); without it, inbox forks exercise the seeded-copy path. A `fork.delay_ms` file (milliseconds, read per request) slows `session/fork`/`session/new` so the inbox `[Forking]` marker can be captured mid-flight; its line stays until the fork lands.

## How to get to it (user POV)

1. Start `:Coterie mock`; send a prompt. Buffer name is `acp://<project>-<id>` (e.g. `acp://coterie-nvim-3f9a1c2b7d4e`), where `<id>` is an opaque unique session id and `<project>` is the cwd root basename; no harness, worker label, or pid is encoded. The same static `id` is recorded in session history (`acp-sessions.json`).
2. Run `:Coterie new` to open another mock thread in the same window; the first buffer is hidden but still running.
3. Change model/effort with commands; run `:Coterie resume` to see the session list (uses the agent's `session/list`).
4. Type `:Coterie mock <query>` and use cmdline completion to pick a mock session by id, title, or cwd; run `:Coterie mock <session-id>` to resume it.
5. Run `:restart`; Neovim restarts and the previous ACP window/session returns resumed.

## Driving it with coterie-verify

```bash
V=.agents/skills/verify-coterie/scripts/coterie-verify.sh
$V launch sess1
$V send sess1 ':Coterie mock' Enter
$V wait sess1 'require("acp").info().draft and require("acp").info().status == "idle"' 10
$V send sess1 'i'
$V type sess1 'session one'
$V send sess1 Escape
$V send sess1 ':w' Enter
$V wait sess1 'require("acp").info().turn_seq == 1 and not require("acp").info().busy' 10
$V rpc sess1 'vim.fn.expand("%:t")'
$V send sess1 ':Coterie new' Enter
$V wait sess1 'require("acp").info().draft and require("acp").info().status == "idle"' 10
$V rpc sess1 'vim.inspect(vim.tbl_map(function(s) local i=s.info(); return {id=i.session_id, token=i.token, buf=i.buf, status=i.status} end, require("acp.registry").all_sessions()))'
$V send sess1 ':Coterie reload' Enter
```

History/resume and restore evidence:

```bash
$V rpc sess1 'vim.inspect(require("acp").complete_session(""))'
$V rpc sess1 'vim.inspect(require("acp").complete_session("", { harness = "mock" }))'
$V send sess1 ':Coterie resume' Enter
$V pane sess1 /tmp/coterie-verify/sess1/evidence/resume-pane.txt
$V send sess1 ':Coterie mock ' Tab
$V pane sess1 /tmp/coterie-verify/sess1/evidence/harness-session-completion-pane.txt
```

For `:restart`, start a fresh instance (`$V launch restart1`), write `/tmp/coterie-verify/restart1/state/nvim/acp-restore.json` only via a real run: drive `:Coterie mock`, send a prompt, then `$V send restart1 ':restart' Enter`, wait for the RPC socket to answer again, and inspect `vim.fn.expand("%:t")` and `require("acp").info().status == "ready"`.

## Gotchas

- `:restart` is Neovim 0.13+ built-in; it needs a real TUI/session file. The harness socket path is reused after restart, so `$V rpc restart1 ...` may fail briefly during restart; poll with `sleep` before asserting.
- `:Coterie resume` uses `vim.ui.select` (blocking UI) when no session id is passed; in a TUI it opens a picker. Either pass a session id (`:Coterie resume <session-id>`) or drive the picker with keys and capture the pane.
- The mock's `session/list` returns all sessions created in that mock process; after `:Coterie new`, two entries exist. Resuming replays nothing from the mock beyond returning `configOptions`; verify the reattached buffer name/status rather than expecting old transcript text.
- Draft buffers are named `coterie://new/<token>` and become `acp://<project>-<id>` (or `acp://<id>` if no project) on the first send. They do not encode harness, worker name, ACP session id, or process pid, and do not change when those change. History stores `id` and `buffer`; restore matches by buffer name and reuses `id`, so restored sessions keep the same id and buffer name across restarts.
- Hidden session buffers remain loaded/listed; `:bd`/`:bw` closes and stops the session, while closing the window keeps it alive.
