CyDo no longer freezes while creating worktrees for sub-tasks

The `Task` and `CreateWorktree` tools create worktrees in the background. A sub-task appears once its worktree is ready. Archiving or restoring a task tree waits for worktree creation in that tree to finish, and worktree creation waits for any archive or restore already in progress.
