Keep task history and turn state accurate

JSON formatting and nested fields no longer cause missing or spurious messages in Copilot replay, incorrect Copilot fork points, or missing Claude live text.

Tool payloads can no longer add spurious user messages to abbreviated history, create false message checkpoints, or finish a turn early. Claude undo recognizes rewind markers across JSON layouts.

Context-compaction reminders now follow compaction events, so similar text in unrelated tool payloads no longer triggers a reminder.

Commits: eabf804c cdf87f26 fc221974 a24f3a15 ba17de66 7dfb0a1b cb49491e
