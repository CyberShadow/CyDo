Prevent duplicate session-start instructions when sending messages in quick succession

When two messages arrive together for a new task, such as after a reconnect, only the first receives the session-start instructions. This also prevents a backend crash when starting a Codex task.
