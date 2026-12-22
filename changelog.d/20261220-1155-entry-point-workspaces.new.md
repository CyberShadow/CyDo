Limit which entry points can be used in a workspace

Set `allowed_entry_points` on a workspace in `config.yaml` to list the only entry points it offers. Omit it to allow every entry point.

Set `workspaces` on a user entry point in `task-types.yaml` to list the workspaces where it can be used. An empty or omitted list allows every workspace.

Both limits apply to the new-task picker, to drafts, to tasks created by agents, and to the types a task can be changed to.
