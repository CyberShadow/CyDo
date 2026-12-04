Claude sessions load your claude.ai connectors again

CyDo no longer turns off claude.ai connectors (Google Sheets, Gmail, and so on) in Claude sessions, so they behave as in the Claude Code TUI. To keep them out of CyDo sessions, set `ENABLE_CLAUDEAI_MCP_SERVERS` to `false` in the agent's `sandbox.env`, or set `disableClaudeAiConnectors` in your Claude Code settings. Connectors that show up as needing authentication can be signed in or disconnected on claude.ai.
