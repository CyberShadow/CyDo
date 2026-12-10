Blocking CyDo tools identify the event that woke them

Blocking Task, Ask, Request and Answer calls return the event that woke the call under `incoming_event`. When a different event wakes Task, Ask or Request while its own result is still pending, `result` describes that request and `note` explains how its eventual result will arrive.
