Blocking CyDo tools explain why they returned and what is pending

Waiting Task, Ask, Request and Answer calls return together when inbox entries arrive. Each call lists the entries routed to it under `events`. A separate `result` describes its work and includes a delivery note. Work still in progress has status `in_progress`, and an Answer that waited reports `complete`. When a call was backgrounded or a parallel call received the events, `interruption` explains why it returned.
