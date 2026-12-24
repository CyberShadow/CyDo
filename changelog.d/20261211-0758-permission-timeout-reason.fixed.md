Permission prompts and their timeout denials explain why approval was needed

A permission prompt now shows the reason Claude gives for asking, including one from a `PreToolUse` hook in your Claude Code settings, or from CyDo's own permission policy.

When a permission prompt times out, the denial now includes the agent's reason for requesting approval when one was provided. The agent can use that reason to adjust its tool call.
