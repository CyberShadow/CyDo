Shared-worktree tasks must finish background work before calling Task, Ask, Answer or Request

When CyDo can observe background jobs and another writable task shares your worktree, these calls return an error that names the running jobs. This also applies when a Task call would create a writable child in your worktree. Wait for the jobs to finish or stop them, then retry the call.
