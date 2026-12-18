Codex sub-tasks wait on long commands instead of polling every minute

Agentic Codex tasks receive guidance to wait for builds and tests in a single long call. Your conversations and singleton tasks keep Codex's stock guidance. To customize the guidance, override `prompts/codex_agentic_waits.md` in `~/.config/cydo/defs/` or the project's `.cydo/defs/`. An empty override keeps Codex's stock prompt.

Existing agentic threads pick up the guidance on their next resume, which adds one copy of the new instructions to their history.
