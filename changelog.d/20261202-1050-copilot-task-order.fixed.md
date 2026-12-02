Fix a backend crash when Copilot launches a second batch while a child awaits an answer

Copilot tool requests now run after earlier events from the same turn. When an Answer call is still waiting for a sibling task, the parent stays waiting as the tool arguments arrive.
