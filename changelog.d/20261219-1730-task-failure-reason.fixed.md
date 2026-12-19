Failed tasks keep their failure reason after a reload or server restart

The "Session failed" note now comes from a stored failure reason, so it no longer disappears when the history reloads or the server restarts. Every failed task records why it failed, including user kills and failed agent turns. A parent now receives a failed sub-task's last output in `summary` and the failure reason in `error`, which no longer overwrites the output.

Codex and Claude API failures show the error in the turn's error details, separate from the output. The Errors disclosure opens automatically on failed, uninterrupted turns for all agents.
