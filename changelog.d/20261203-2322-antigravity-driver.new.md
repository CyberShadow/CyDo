Add Google Antigravity CLI (`agy`) driver over ACP

CyDo now supports Google Antigravity CLI (`driver: agy`) over the Agent Client Protocol (`agy acp`), including live sessions, resume and session history replay via `session/load`, live model and effort switching, MCP workflow tools, one-shot completions, quota polling via `agy usage --json` for the default profile, native tool renderers, and tracked-file diffs for `write_file` and `edit_file`.

Antigravity requires Google account sign-in. Run `agy acp --login` in a terminal to sign in. CyDo ignores API keys and Application Default Credentials when selecting sign-in, and shows the agent as unavailable if its environment sets `AGY_ADC_AUTH`. Task and history workers use the normal Antigravity profile, and existing conversations can be imported. Antigravity tasks do not support forking or undo. CyDo is tested with Antigravity CLI 1.5.31.
