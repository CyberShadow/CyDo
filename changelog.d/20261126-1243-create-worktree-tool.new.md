Start work in a Git worktree without reopening the task

A Git-backed root task whose workflow can reach a `worktree: require` edge can use the `CreateWorktree` tool to create or adopt a worktree while its session is open.

A read-only task can write to its own worktree and Git metadata. Shared worktrees stay read-only for those tasks.

Commits: 043eea0b ed2b37c4
