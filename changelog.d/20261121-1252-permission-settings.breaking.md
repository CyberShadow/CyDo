Update Claude permission settings and review the new defaults

Replace workspace-level `permission_policy` with `permissions.policy`. Set permissions globally, by agent, and by workspace. Use `permissions.auto_mode` to enable Claude Code auto mode and `permissions.prompt_timeout` to set the prompt deadline.

Claude tool calls now go through CyDo’s permission policy hook. Previously, sessions without a configured policy used `--dangerously-skip-permissions`. The default now prompts for Claude-flagged calls in interactive tasks and denies them immediately in non-interactive tasks. Set `permissions.policy` explicitly if your deployment needs different behavior.

Commits: 5fa27df6 7f3fb023 e34f2199 f7b77355
