Upgrade custom Codex installations to use the new history and undo controls

For a custom Codex installation, upgrade to the supported 0.171.0 release and keep its vendor directory with the CLI. Undo starts from the opening user message of a turn. Fork before a later user message to reuse that message as the new task’s draft. Older threads can still be read and forked. Undo requires a newer thread. CyDo no longer supports editing messages or raw history for Codex tasks. To revise a prompt, undo at the opening user message of a turn and resend it, or fork at an available boundary. Abandoned turns in history are marked as interrupted. Copilot no longer shows the message-edit action.

CyDo waits for Codex to confirm API key sign-in before opening the task.

Commits: 65a5d12c c893935a a5677b88 b3de2bd6 4e2406c4 263c9915
