Plan usage refreshes by default

CyDo polls Claude account usage when a session starts, after each completed turn, and every 20 minutes while the session is live. CyDo polls Codex usage at session start and every 20 minutes while the session is live. Set an agent's `usage_polling_period` to a different turn count, duration, or both. Set `usage_polling_period: never` to disable polling.
