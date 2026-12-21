Blocking CyDo tools explain why they returned and what is pending

Blocking Task, Ask, Request and Answer calls identify the event that woke them under `incoming_event`. A separate `result` describes the call's own work with an `in_progress` or `complete` status and a `note` about any pending delivery. When a call is backgrounded or returns early to let you answer a question, `interruption` explains why. The UI shows the interruption and call outcome before any incoming event.
