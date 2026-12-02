Undo backups now keep every turn, and undo no longer reverts message edits made while the session was stopped.

Undoing an earlier turn in a running Copilot session, undoing a Claude response or a busy Claude session, or undoing after resuming Claude without a prompt could omit the latest turns from the `(pre-undo)` backup or restore the previous text of a message edited while stopped. Undo now uses the transcript left on disk after the session stops.
