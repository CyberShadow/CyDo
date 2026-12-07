The agent picker disables agents with invalid executable overrides

The picker now checks that an agent's executable resolves before enabling it. An override that points to a missing or nonexecutable file no longer makes the agent selectable.

Commits: 44819e609
