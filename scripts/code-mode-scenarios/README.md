# Code Mode agent scenarios

These scenarios drive hidden real Coterie workers in a fresh isolated Neovim instance and verify that agents can discover the guide and use Coterie Code Mode to solve or collaborate on a task. They do not touch the main Coterie session.

Run from the repository root:

```sh
scripts/code-mode-scenarios/run.py
```

Run one scenario:

```sh
scripts/code-mode-scenarios/run.py guide-discovery
scripts/code-mode-scenarios/run.py collaboration
```

The runner prints the evidence directory and exits non-zero if a scenario fails. Evidence includes replies, full worker transcripts, session metadata, and workspace files.

## Scenarios

- `guide-discovery`: launches a worker in an empty workspace and asks it to discover the Coterie guide, all tool names, configured harnesses, its own `list_agents` marker, and the guide's problem-finding sentence. The worker gets no tool names or paths in the prompt. Passing requires the report to contain the real guide path, all tool names, the configured harness name, the worker name and `(you)` marker, and the exact problem-finding sentence from `skills/coterie/SKILL.md`.
- `collaboration`: launches a `scout` worker holding a secret and a `lead` worker in a small workspace with a missing-number issue. The lead must find `scout`, obtain the missing number through Coterie, write `42` to `answer.txt`, and `scout`'s transcript must show the message from `lead` and its reply `17`.

## Configuration

Environment overrides:

- `SCENARIO_ROOT` — evidence root, default `/tmp/opencode/coterie-scenarios`.
- `SCENARIO_HARNESS` — Coterie harness name, default `opencode`.
- `SCENARIO_CMD` — harness command, default `opencode acp`.
- `SCENARIO_MODEL` — worker model, default `opencode-go/deepseek-v4.1-flash`. Set to an empty string to use the harness default.
- `SCENARIO_EFFORT` — worker effort, default `low`. Set to an empty string to omit.
- `SCENARIO_TIMEOUT` — seconds to wait for each worker turn, default `120`.
- `SCENARIO_KEEP=1` — leave the isolated Neovim instance running for inspection.

For `opencode`, the runner exposes the real `XDG_DATA_HOME` to the harness worker so authenticated models are available; Coterie state remains isolated under the run directory.
