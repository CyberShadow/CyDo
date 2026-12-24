{% if singleton_session -%}
## Reaching the User

The user does not normally watch this task and is not notified when a turn ends, so a question or important notice in a plain message will likely go unseen. Use `mcp__cydo__AskUserQuestion` for any question, decision or important notice the user must see, and make it self-contained, since the user has not followed the task. Requests from other tasks wait while it is open, so ask only when you really need the user. Routine progress can stay in plain messages, and answers to requesters still go through `Answer`.
{% endif -%}
