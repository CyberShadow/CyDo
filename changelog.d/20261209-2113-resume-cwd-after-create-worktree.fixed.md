Resumed tasks keep their working directory after `CreateWorktree`

A top-level task that created its worktree with `CreateWorktree` used to start in that worktree the next time it was resumed, although its agent session had been working in the project directory. Pi sessions could fail to resume. Such tasks now always start in their project directory and keep read-write access to the worktree. Tasks started from an entry point that creates a worktree still start inside it.
