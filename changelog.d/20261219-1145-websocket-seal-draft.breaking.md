Raw WebSocket clients send messages with `seal_draft`

The WebSocket `message` request and message content on `create_task` have been removed. Create a task with its composer draft, then send `seal_draft` with the task's current draft revision, a fresh item UUID, the text and image IDs to send, and the remaining composer text. Watch `draft_updated` for delivery or a return to the composer.
