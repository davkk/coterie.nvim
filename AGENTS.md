# Coterie core principles and rules

- Coterie is a harness-agnostic Neovim ACP client.
- Harness entries and their quirks live in the user's `vim.g.coterie` config.
- Keep core code generic and harness-agnostic. Do not hardcode harness names, commands, or harness-specific branches in `lua/` or `plugin/`. Put harness differences behind config entries and hooks.
- Move special handling to user config instead of adding it to core. If a harness needs a workaround, expose the hook or option that the user can set in their `vim.g.coterie` entry.
- No backward-compatibility shims, fallbacks, or migrations unless asked. Current behavior is the baseline; earlier prototypes are not contracts.
- Keep changes minimal and simple. Build what was asked, not speculative features or abstractions. Keep one source of truth, remove duplication and dead code left by earlier experiments, and name config keys and commands consistently.
- Keep `skills/coterie/SKILL.md` short, harness-agnostic, and free of prescribed process or harness-specific prompts. Give goals, tools, and limits; let the agent decide how to work.
- Rendered UI text is ASCII only, except a middot (`·`) used as a separator and an asterism (`⁂`) used as the coterie logo.
