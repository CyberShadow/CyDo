Claude agents with their own `CLAUDE_CONFIG_DIR` no longer get write access to `~/.claude.json`

When `CLAUDE_CONFIG_DIR` is set, Claude uses `$CLAUDE_CONFIG_DIR/.claude.json` for its global state. CyDo now mounts `~/.claude.json` only when `CLAUDE_CONFIG_DIR` is unset in the agent's environment.
